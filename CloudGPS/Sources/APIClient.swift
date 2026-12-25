import Foundation
import CoreLocation

struct APIError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct CloudUser {
    var name: String
    var email: String
    var role: String
}

struct CloudDevice: Identifiable {
    let id: String
    let name: String
    let model: String
    let ios: String
    let udid: String
    let online: Bool
    let pending: Bool
    let pendingAction: String
    let isSimulating: Bool
    let position: [Double]?
    let desiredPosition: [Double]?
    let lastError: String
    let lastSeen: Double
    let bridgeOnline: Bool

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "iPhone" : trimmed
    }

    var subtitle: String {
        var parts: [String] = []
        if !model.isEmpty { parts.append(model) }
        if !ios.isEmpty { parts.append("iOS \(ios)") }
        if !udid.isEmpty { parts.append("尾号 \(String(udid.suffix(6)))") }
        return parts.joined(separator: " · ")
    }

    var coordinate: CLLocationCoordinate2D? {
        guard let p = position ?? desiredPosition, p.count >= 2 else { return nil }
        return CLLocationCoordinate2D(latitude: p[0], longitude: p[1])
    }

    static func from(_ d: [String: Any]) -> CloudDevice {
        func str(_ k: String) -> String { (d[k] as? String) ?? "" }
        func bool(_ k: String) -> Bool {
            if let b = d[k] as? Bool { return b }
            if let n = d[k] as? NSNumber { return n.boolValue }
            return false
        }
        func coord(_ k: String) -> [Double]? {
            guard let arr = d[k] as? [Any], arr.count >= 2 else { return nil }
            let nums = arr.compactMap { ($0 as? NSNumber)?.doubleValue }
            return nums.count >= 2 ? [nums[0], nums[1]] : nil
        }
        return CloudDevice(
            id: str("id"),
            name: str("name"),
            model: str("model"),
            ios: str("ios"),
            udid: str("udid"),
            online: bool("online"),
            pending: bool("pending"),
            pendingAction: str("pending_action"),
            isSimulating: bool("is_simulating"),
            position: coord("position"),
            desiredPosition: coord("desired_position"),
            lastError: str("last_error"),
            lastSeen: (d["last_seen"] as? NSNumber)?.doubleValue ?? 0,
            bridgeOnline: bool("bridge_online")
        )
    }
}

struct CloudPlace: Identifiable {
    let id: String
    let name: String
    let lat: Double
    let lon: Double

    static func from(_ p: [String: Any]) -> CloudPlace {
        CloudPlace(
            id: (p["id"] as? String) ?? UUID().uuidString,
            name: (p["name"] as? String) ?? "地点",
            lat: (p["lat"] as? NSNumber)?.doubleValue ?? 0,
            lon: (p["lon"] as? NSNumber)?.doubleValue ?? 0
        )
    }
}

final class APIClient {
    static let shared = APIClient()

    private let defaults = UserDefaults.standard
    private let tokenKey = "cloud_token"
    private let baseKey = "cloud_base"
    private let deviceIDKey = "cloud_device_id"
    private let userNameKey = "cloud_user_name"
    private let userEmailKey = "cloud_user_email"
    private let userRoleKey = "cloud_user_role"
    let defaultBase = "https://songguo.qd.je/cloud-api"

    private init() {}

    var token: String { defaults.string(forKey: tokenKey) ?? "" }
    var isLoggedIn: Bool { !token.isEmpty }

    var cloudBase: String {
        get {
            let saved = (defaults.string(forKey: baseKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return saved.isEmpty ? defaultBase : saved
        }
        set {
            var v = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            while v.hasSuffix("/") { v.removeLast() }
            defaults.set(v, forKey: baseKey)
        }
    }

    var deviceID: String {
        if let saved = defaults.string(forKey: deviceIDKey), !saved.isEmpty { return saved }
        let v = "ios-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        defaults.set(v, forKey: deviceIDKey)
        return v
    }

    var savedUser: CloudUser {
        CloudUser(
            name: defaults.string(forKey: userNameKey) ?? "",
            email: defaults.string(forKey: userEmailKey) ?? "",
            role: defaults.string(forKey: userRoleKey) ?? ""
        )
    }

    private func clearUser() {
        defaults.removeObject(forKey: tokenKey)
        defaults.removeObject(forKey: userNameKey)
        defaults.removeObject(forKey: userEmailKey)
        defaults.removeObject(forKey: userRoleKey)
    }

    private func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> [String: Any] {
        let base = cloudBase
        guard let url = URL(string: base + path) else {
            throw APIError("云端服务地址无效：\(base)")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let tk = token
        if !tk.isEmpty {
            req.setValue("Bearer \(tk)", forHTTPHeaderField: "Authorization")
        }
        req.setValue(deviceID, forHTTPHeaderField: "X-Device-Id")
        if let body = body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: req)
        } catch {
            throw APIError("连不上云端：\(error.localizedDescription)")
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let obj = ((try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any]) ?? [:]
        if !(200..<300).contains(code) || (obj["ok"] as? Bool == false) {
            if let detail = obj["detail"] as? String, !detail.isEmpty {
                throw APIError(detail)
            }
            if let detailArr = obj["detail"] as? [[String: Any]],
               let msg = detailArr.first?["msg"] as? String, !msg.isEmpty {
                throw APIError(msg)
            }
            if let err = obj["error"] as? String, !err.isEmpty {
                throw APIError(err)
            }
            if let errObj = obj["error"] as? [String: Any],
               let msg = errObj["message"] as? String, !msg.isEmpty {
                throw APIError(msg)
            }
            if let msg = obj["message"] as? String, !msg.isEmpty {
                throw APIError(msg)
            }
            if code == 401 || code == 403 {
                throw APIError("账号登录已失效，请重新登录")
            }
            throw APIError("请求失败（HTTP \(code)）")
        }
        return obj
    }

    func login(identifier: String, password: String) async throws -> CloudUser {
        let clean = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !password.isEmpty else {
            throw APIError("请输入账号和密码")
        }
        let body: [String: Any] = [
            "identifier": clean,
            "password": password,
            "device_id": deviceID,
            "device_name": "iPhone 辅助端",
            "platform": "ios",
        ]
        let obj = try await request("POST", "/auth/login", body: body)
        guard let tk = obj["token"] as? String, !tk.isEmpty else {
            throw APIError("登录返回缺少凭证")
        }
        let u = (obj["user"] as? [String: Any]) ?? [:]
        let name = (u["name"] as? String) ?? (u["nickname"] as? String) ?? (u["email"] as? String) ?? clean
        let email = (u["email"] as? String) ?? clean
        let role = (u["role"] as? String) ?? ""
        defaults.set(tk, forKey: tokenKey)
        defaults.set(name, forKey: userNameKey)
        defaults.set(email, forKey: userEmailKey)
        defaults.set(role, forKey: userRoleKey)
        return CloudUser(name: name, email: email, role: role)
    }

    func logout() {
        clearUser()
    }

    func fetchDevices() async throws -> ([CloudDevice], [CloudPlace]) {
        let obj = try await request("GET", "/devices")
        let rawDevices = (obj["devices"] as? [[String: Any]]) ?? []
        let rawPlaces = (obj["places"] as? [[String: Any]]) ?? []
        return (rawDevices.map { CloudDevice.from($0) }, rawPlaces.map { CloudPlace.from($0) })
    }

    /// 按本机配对文件哈希（自证）或云端设备 UDID 取回配对备份；不传参数时仅兼容旧版返回账号最新一份。
    func fetchPairingBackup(udid: String = "", sha256: String = "") async throws -> (data: Data?, udid: String) {
        var path = "/bridge/pairing"
        if !sha256.isEmpty {
            let v = sha256.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? sha256
            path += "?pairing_sha256=\(v)"
        } else if !udid.isEmpty {
            let v = udid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? udid
            path += "?device_udid=\(v)"
        }
        let obj = try await request("GET", path)
        guard let pairing = obj["pairing"] as? [String: Any],
              let b64 = pairing["plist_b64"] as? String, !b64.isEmpty,
              let data = Data(base64Encoded: b64) else { return (nil, "") }
        return (data, (pairing["udid"] as? String) ?? "")
    }

    /// 账号下已同步的 iPhone 配对摘要（只返回 UDID/名称等，不含配对私钥）。
    func fetchPairingUDIDs() async throws -> [String] {
        let obj = try await request("GET", "/bridge/pairings")
        let raw = (obj["pairings"] as? [[String: Any]]) ?? []
        return raw.compactMap { $0["udid"] as? String }.filter { !$0.isEmpty }
    }

    /// iOS 一对一上报本机状态：云端按配对哈希只匹配这一台 iPhone。
    func iosHeartbeat(pairingSHA256: String, name: String, ios: String,
                      position: [Double]?, isSimulating: Bool,
                      linkWarm: Bool) async throws -> (device: CloudDevice, udid: String) {
        var body: [String: Any] = [
            "pairing_sha256": pairingSHA256,
            "name": name,
            "model": "",
            "ios": ios,
            "is_simulating": isSimulating,
            "link_warm": linkWarm,
        ]
        if let p = position, p.count >= 2 {
            body["position"] = p
        } else {
            body["position"] = NSNull()
        }
        let obj = try await request("POST", "/ios/heartbeat", body: body)
        let d = (obj["device"] as? [String: Any]) ?? [:]
        let p = (obj["pairing"] as? [String: Any]) ?? [:]
        return (CloudDevice.from(d), (p["udid"] as? String) ?? "")
    }

    func setLocation(deviceID: String, lat: Double, lon: Double) async throws {
        let enc = deviceID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? deviceID
        _ = try await request("POST", "/devices/\(enc)/set", body: ["lat": lat, "lon": lon])
    }

    func clearLocation(deviceID: String) async throws {
        let enc = deviceID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? deviceID
        _ = try await request("POST", "/devices/\(enc)/clear", body: [:])
    }

    func addPlace(name: String, lat: Double, lon: Double) async throws -> [CloudPlace] {
        let obj = try await request("POST", "/places", body: ["name": name, "lat": lat, "lon": lon])
        let raw = (obj["places"] as? [[String: Any]]) ?? []
        return raw.map { CloudPlace.from($0) }
    }

    func removePlace(id: String) async throws -> [CloudPlace] {
        let enc = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let obj = try await request("DELETE", "/places/\(enc)")
        let raw = (obj["places"] as? [[String: Any]]) ?? []
        return raw.map { CloudPlace.from($0) }
    }
}