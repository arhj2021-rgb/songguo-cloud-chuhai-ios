import Foundation
import SwiftUI
import UIKit
import MapKit
import CoreLocation

struct MapPoint: Identifiable {
    let id: String
    let coordinate: CLLocationCoordinate2D
    let title: String
}

@MainActor
final class AppModel: ObservableObject {
    @Published var loggedIn: Bool = APIClient.shared.isLoggedIn
    @Published var userName: String = APIClient.shared.savedUser.name
    @Published var userEmail: String = APIClient.shared.savedUser.email
    @Published var userRole: String = APIClient.shared.savedUser.role

    @Published var identifier: String = APIClient.shared.savedUser.email
    @Published var password: String = ""
    @Published var cloudBase: String = APIClient.shared.cloudBase
    @Published var showServerSettings: Bool = false

    @Published var devices: [CloudDevice] = []
    @Published var cloudPlaces: [CloudPlace] = []
    @Published var localPlaces: [CloudPlace] = []
    @Published var selectedID: String?

    /// 收藏 = 本机收藏 + 云端收藏；未登录也能收藏常用地点。
    var places: [CloudPlace] { localPlaces + cloudPlaces }

    private static let localPlacesKey = "cg_local_places_v1"
    private static let simActiveKey = "cg_local_sim_active_v1"
    private static let simLatKey = "cg_local_sim_lat_v1"
    private static let simLonKey = "cg_local_sim_lon_v1"
    private static let simNameKey = "cg_local_sim_name_v1"
    private static let simLockedKey = "cg_local_sim_locked_v1"

    init() {
        // 本机定位改走内置 Reloc 虚拟外设内核，不再启动 EMProxy/Shadowrocket 回环服务。
        localPlaces = AppModel.loadLocalPlaces()
        restorePersistedSimState()
    }

    /// 小火箭定位通道（Reloc2）坐标保存在 VPS 服务端，App 杀掉重开后仍然生效；
    /// 冷启动恢复上次下发的目标点与状态，界面不会误显示成真实位置。
    private func restorePersistedSimState() {
        let d = UserDefaults.standard
        guard d.bool(forKey: Self.simActiveKey),
              d.object(forKey: Self.simLatKey) != nil,
              d.object(forKey: Self.simLonKey) != nil else {
            clearPersistedSimState()
            localSimulating = false
            localLat = nil
            localLon = nil
            isLocked = false
            return
        }
        let lat = d.double(forKey: Self.simLatKey)
        let lon = d.double(forKey: Self.simLonKey)
        localSimulating = true
        localLat = lat
        localLon = lon
        isLocked = d.bool(forKey: Self.simLockedKey)
        targetLat = lat
        targetLon = lon
        let savedName = d.string(forKey: Self.simNameKey) ?? ""
        targetName = savedName.isEmpty ? "当前模拟位置" : savedName
        latText = String(format: "%.6f", lat)
        lonText = String(format: "%.6f", lon)
        targetEdited = false
        centerMap(lat: lat, lon: lon, span: 0.06)
    }

    private func persistSimState() {
        let d = UserDefaults.standard
        guard localSimulating, let lat = localLat, let lon = localLon else {
            clearPersistedSimState()
            return
        }
        d.set(true, forKey: Self.simActiveKey)
        d.set(lat, forKey: Self.simLatKey)
        d.set(lon, forKey: Self.simLonKey)
        d.set(targetName, forKey: Self.simNameKey)
        d.set(isLocked, forKey: Self.simLockedKey)
    }

    private func clearPersistedSimState() {
        let d = UserDefaults.standard
        d.removeObject(forKey: Self.simActiveKey)
        d.removeObject(forKey: Self.simLatKey)
        d.removeObject(forKey: Self.simLonKey)
        d.removeObject(forKey: Self.simNameKey)
        d.removeObject(forKey: Self.simLockedKey)
    }

    private static func loadLocalPlaces() -> [CloudPlace] {
        guard let data = UserDefaults.standard.data(forKey: localPlacesKey),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return raw.map { CloudPlace.from($0) }
    }

    private func persistLocalPlaces() {
        let raw: [[String: Any]] = localPlaces.map {
            ["id": $0.id, "name": $0.name, "lat": $0.lat, "lon": $0.lon]
        }
        if let data = try? JSONSerialization.data(withJSONObject: raw, options: []) {
            UserDefaults.standard.set(data, forKey: Self.localPlacesKey)
        }
    }

    // 地图目标点：只在地图上预览，点「改到此处」后才下发到云端。
    @Published var targetLat: Double?
    @Published var targetLon: Double?
    @Published var targetName: String = ""
    @Published var latText: String = ""
    @Published var lonText: String = ""

    @Published var searchQuery: String = ""
    @Published var searchHits: [PlaceHit] = []
    @Published var searching: Bool = false
    @Published var isSatellite: Bool = false
    @Published var isLocked: Bool = false

    @Published var region = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 39.9042, longitude: 116.4074),
        span: MKCoordinateSpan(latitudeDelta: 0.08, longitudeDelta: 0.08)
    )

    @Published var loading: Bool = false
    @Published var busy: Bool = false
    @Published var savingFavorite: Bool = false
    @Published var errorMessage: String = ""
    @Published var noticeMessage: String = ""
    @Published var lastUpdated: Date?

    // 本机自签控制：配对文件存在时由手机自己改定位，不再需要 Windows 桌面桥。
    @Published var localMode: Bool = false
    @Published var localSimulating: Bool = false
    @Published var localLat: Double?
    @Published var localLon: Double?
    @Published var localLog: String = ""
    @Published var diagnosticsRunning: Bool = false
    @Published var localLinkWarm: Bool = false

    // 内置 Reloc 虚拟外设定位引擎状态（由 syncRelocState 定时同步到界面）。
    @Published var relocRunning: Bool = false
    @Published var relocConfirmed: Bool = false
    @Published var relocNeedsRefresh: Bool = false
    @Published var relocStatusText: String = "未启动"
    // 定位下发通道状态：App 下发坐标，电脑端定位桥通过 USB 落到 iPhone
    @Published var reloc2ChannelText: String = "定位通道待命"

    // iOS 端只与云端一对一匹配本机，不列出/不控制账号下的其他 iPhone。
    @Published var cloudSelfMatched: Bool = false
    @Published var cloudSelfDeviceID: String = ""
    @Published var cloudSelfName: String = ""
    @Published var cloudSelfUDID: String = ""
    @Published var cloudSelfModel: String = ""
    @Published var cloudSelfIOS: String = ""
    @Published var cloudSelfOnline: Bool = false
    @Published var cloudSelfLastSync: Date?
    @Published var cloudSyncError: String = ""

    private var lastHeartbeatAt: Date?
    private var lastPairingRestoreAttempt: Date?
    private var targetEdited: Bool = false
    private var pollTask: Task<Void, Never>?

    // 内置 Reloc 虚拟外设定位始终可用：不需要配对文件、不需要 Shadowrocket/VPN。
    var hasLocalPairing: Bool { true }

    var selectedDevice: CloudDevice? {
        if localMode {
            return CloudDevice(
                id: "local-iphone",
                name: "本机 iPhone",
                model: "自签辅助端",
                ios: UIDevice.current.systemVersion,
                udid: cloudSelfUDID,
                online: true,
                pending: false,
                pendingAction: "",
                isSimulating: localSimulating,
                position: localLat.flatMap { lat in localLon.map { [lat, $0] } },
                desiredPosition: nil,
                lastError: "",
                lastSeen: 0,
                bridgeOnline: true
            )
        }
        // iOS 端不提供云端设备切换：没有本机配对时返回空，只能由本机自签通道控制。
        return nil
    }

    var targetCoordinate: CLLocationCoordinate2D? {
        guard let lat = targetLat, let lon = targetLon else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    var deviceCoordinate: CLLocationCoordinate2D? {
        selectedDevice?.coordinate
    }

    var hasTarget: Bool { targetLat != nil && targetLon != nil }

    var targetTitle: String {
        if let lat = targetLat, let lon = targetLon {
            return targetName.isEmpty ? String(format: "目标 %.5f, %.5f", lat, lon) : targetName
        }
        if let d = selectedDevice, d.isSimulating, let p = d.position, p.count >= 2 {
            return String(format: "模拟位置 %.5f, %.5f", p[0], p[1])
        }
        return "还没有选择目标位置"
    }

    var targetSubtitle: String {
        if let lat = targetLat, let lon = targetLon {
            return String(format: "%.5f, %.5f", lat, lon)
        }
        return "搜索国家 / 城市 / 地点，或直接点地图选点"
    }

    var selectedStatusText: String {
        guard let d = selectedDevice else { return "未选择设备" }
        if localMode {
            if localSimulating { return "定位已下发" }
            return "本机控制 · 待改定位"
        }
        if d.pending { return "等待生效…" }
        if d.online {
            if d.isSimulating { return "在线 · 模拟定位中" }
            return "在线 · 真实定位"
        }
        if !d.bridgeOnline { return "离线 · 桌面桥未连接" }
        return "离线 · 请检查 USB 连接"
    }

    var statusMessage: String {
        if !errorMessage.isEmpty { return errorMessage }
        if !noticeMessage.isEmpty { return noticeMessage }
        if let d = selectedDevice, !d.lastError.isEmpty { return d.lastError }
        return ""
    }

    var isStatusError: Bool {
        !errorMessage.isEmpty || (selectedDevice?.lastError.isEmpty == false && noticeMessage.isEmpty)
    }

    func syncRelocState() {
        // 旧版内置虚拟外设引擎只保留代码不再启用；本机定位改由「电脑端定位桥」落位。
        relocRunning = localSimulating
        relocConfirmed = localSimulating
        relocNeedsRefresh = false
        relocStatusText = localSimulating ? "已下发电脑端" : "定位通道待命"
        localLinkWarm = localSimulating
        reloc2ChannelText = localSimulating ? "已下发电脑端" : "定位通道待命"
    }

    /// 与云端网关对账：App 冷启动后如果云端已清除坐标，不再误显示「已生效」。
    func syncRelocTargetFromServer() async {
        do {
            let p = try await Reloc2Controller.shared.query()
            if let p = p {
                if !localSimulating || localLat != p.lat || localLon != p.lon {
                    localSimulating = true
                    localLat = p.lat
                    localLon = p.lon
                    persistSimState()
                }
                relocConfirmed = true
                reloc2ChannelText = "已下发电脑端"
            } else if localSimulating {
                localSimulating = false
                localLat = nil
                localLon = nil
                relocConfirmed = false
                clearPersistedSimState()
                reloc2ChannelText = "定位通道待命"
            }
        } catch {
            // 网络不稳定时保留当前界面状态，不误清目标
        }
        syncRelocState()
    }

    func detectLocalMode() {
        // 内置 Reloc 虚拟外设内核：无需配对文件，也不用 VPN，启动即可进入本机控制。
        localMode = true
        let savedUDID = LocalGPSController.shared.storedDeviceUDID
        if !savedUDID.isEmpty { cloudSelfUDID = savedUDID }
        syncRelocState()
        loggedIn = APIClient.shared.isLoggedIn
    }

    func enterLocalMode() {
        errorMessage = ""
        noticeMessage = ""
        localMode = true
        selectedID = nil
        devices = []
        targetEdited = false
        syncRelocState()
        noticeMessage = "本机定位已就绪：选点后点「改到此处」，电脑端会自动把定位落到 iPhone"
    }

    func runDiagnostics() async {
        guard !diagnosticsRunning else { return }
        diagnosticsRunning = true
        let result = await Reloc2Controller.shared.diagnose()
        syncRelocState()
        localLog = result
        if result.contains("❌") {
            errorMessage = result.components(separatedBy: "\n").first(where: { $0.contains("❌") }) ?? result
            noticeMessage = ""
        } else {
            errorMessage = ""
            noticeMessage = "定位通道检测完成"
        }
        diagnosticsRunning = false
        await syncCloudSelf(force: true)
    }

    /// 兼容旧入口：现在不需要安装任何小火箭配置。
    func installReloc2Setup() {
        errorMessage = ""
        noticeMessage = "当前版本不需要配置小火箭：保持 USB 连接，点「改到此处」即可"
    }

    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                self?.syncRelocState()
                if tick % 4 == 0 {
                    await self?.syncRelocTargetFromServer()
                }
                if tick % 3 == 0 {
                    await self?.refresh(silent: true)
                }
                tick += 1
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    func login() async {
        guard !loading else { return }
        errorMessage = ""
        noticeMessage = ""
        loading = true
        let baseInput = cloudBase.trimmingCharacters(in: .whitespacesAndNewlines)
        if !baseInput.isEmpty { APIClient.shared.cloudBase = baseInput }
        cloudBase = APIClient.shared.cloudBase
        do {
            let u = try await APIClient.shared.login(identifier: identifier, password: password)
            userName = u.name
            userEmail = u.email
            userRole = u.role
            password = ""
            loggedIn = true
            await refresh(silent: false)
        } catch {
            errorMessage = error.localizedDescription
        }
        loading = false
    }

    func logout() {
        APIClient.shared.logout()
        loggedIn = false
        devices = []
        cloudPlaces = []
        selectedID = nil
        password = ""
        errorMessage = ""
        noticeMessage = ""
        targetLat = nil
        targetLon = nil
        targetName = ""
        latText = ""
        lonText = ""
        targetEdited = false
        searchQuery = ""
        searchHits = []
        isLocked = false
        cloudSelfMatched = false
        cloudSelfOnline = false
        cloudSelfLastSync = nil
        cloudSyncError = ""
        lastHeartbeatAt = nil
    }

    func refresh(silent: Bool) async {
        guard APIClient.shared.isLoggedIn else {
            loggedIn = false
            if localMode { syncTargetFromDeviceIfNeeded(center: false) }
            return
        }
        do {
            // iOS 端只取收藏；账号下的其他 iPhone 不进入本机设备列表，更不能被本机控制。
            let (_, ps) = try await APIClient.shared.fetchDevices()
            cloudPlaces = ps
            lastUpdated = Date()
            if localMode {
                await syncCloudSelf(force: false)
                syncTargetFromDeviceIfNeeded(center: false)
            }
            if !silent || errorMessage.hasPrefix("连不上云端") {
                errorMessage = ""
            }
        } catch {
            if let e = error as? APIError, e.message.contains("失效") {
                APIClient.shared.logout()
                loggedIn = false
                errorMessage = e.message
            } else if !silent {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 重装后只恢复「本机」的配对：优先用 Keychain 记住的 UDID；没记住时只有账号里恰好一台才恢复，
    /// 多台且无法确认本机身份时绝不随便拿别的 iPhone 配对，也不在 iOS 端显示其他设备。
    private func restoreOwnPairingIfNeeded() async {
        if LocalGPSController.shared.hasPairingFile { return }
        if let t = lastPairingRestoreAttempt, Date().timeIntervalSince(t) < 10 { return }
        lastPairingRestoreAttempt = Date()
        do {
            var targetUDID = LocalGPSController.shared.storedDeviceUDID
            if targetUDID.isEmpty {
                let udids = try await APIClient.shared.fetchPairingUDIDs()
                if udids.count == 1 {
                    targetUDID = udids[0]
                } else if udids.count > 1 {
                    cloudSelfMatched = false
                    cloudSyncError = "本机还没配对：请用 Windows 配对工具给这台 iPhone 写入配对文件（iOS 端只一对一匹配本机，不会读取或控制其他 iPhone）"
                    return
                }
            }
            guard !targetUDID.isEmpty else { return }
            let (data, udid) = try await APIClient.shared.fetchPairingBackup(udid: targetUDID)
            guard let data, LocalGPSController.shared.importPairingData(data) else { return }
            let realUDID = udid.isEmpty ? targetUDID : udid
            LocalGPSController.shared.storedDeviceUDID = realUDID
            cloudSelfUDID = realUDID
            cloudSelfMatched = false
            localMode = true
            selectedID = nil
            noticeMessage = "已从云端恢复本机配对"
        } catch {
            cloudSyncError = error.localizedDescription
        }
    }

    /// iOS 端一对一同步：用本机配对文件哈希证明身份，只更新云端里这一台 iPhone 的状态与位置。
    func syncCloudSelf(force: Bool = false) async {
        guard localMode, APIClient.shared.isLoggedIn else { return }
        if !force, let t = lastHeartbeatAt, Date().timeIntervalSince(t) < 8 { return }
        guard let sha = LocalGPSController.shared.pairingSHA256 else {
            // 外设定位模式不依赖配对文件：保留云端收藏/登录，但不假装已配对到云端。
            cloudSelfMatched = false
            cloudSyncError = ""
            cloudSelfName = "本机定位模式"
            return
        }
        lastHeartbeatAt = Date()
        var pos: [Double]?
        if localSimulating, let lat = localLat, let lon = localLon { pos = [lat, lon] }
        do {
            let res = try await APIClient.shared.iosHeartbeat(
                pairingSHA256: sha,
                name: UIDevice.current.name,
                ios: UIDevice.current.systemVersion,
                position: pos,
                isSimulating: localSimulating,
                linkWarm: LocalGPSController.shared.hasOpenLink)
            cloudSelfMatched = true
            cloudSelfDeviceID = res.device.id
            cloudSelfName = res.device.displayName
            cloudSelfModel = res.device.model
            cloudSelfIOS = res.device.ios
            cloudSelfOnline = res.device.online
            cloudSelfLastSync = Date()
            cloudSyncError = ""
            if !res.udid.isEmpty {
                cloudSelfUDID = res.udid
                LocalGPSController.shared.storedDeviceUDID = res.udid
            }
        } catch {
            let msg = error.localizedDescription
            if msg.contains("没有匹配") || msg.contains("配对记录") || msg.contains("未配对") {
                cloudSelfMatched = false
            }
            cloudSyncError = msg
        }
    }

    private func syncTargetFromDeviceIfNeeded(center: Bool) {
        guard !targetEdited, let d = selectedDevice else { return }
        if let p = d.position ?? d.desiredPosition, p.count >= 2 {
            let changed = targetLat == nil || targetLon == nil ||
                abs((targetLat ?? 0) - p[0]) > 0.0001 ||
                abs((targetLon ?? 0) - p[1]) > 0.0001
            targetLat = p[0]
            targetLon = p[1]
            latText = String(format: "%.6f", p[0])
            lonText = String(format: "%.6f", p[1])
            if changed || targetName.isEmpty {
                targetName = d.isSimulating ? "当前模拟位置" : "当前定位"
            }
            if center && changed {
                centerMap(lat: p[0], lon: p[1], span: 0.06)
            }
        } else {
            targetLat = nil
            targetLon = nil
            targetName = ""
            latText = ""
            lonText = ""
        }
    }

    func selectDevice(_ device: CloudDevice) {
        // iOS 端一对一专属：不切换到账号下的其他 iPhone。
        guard !localMode else { return }
    }

    func centerMap(lat: Double, lon: Double, span: Double = 0.06) {
        region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: lat, longitude: lon),
            span: MKCoordinateSpan(latitudeDelta: span, longitudeDelta: span)
        )
    }

    func zoomMap(by factor: Double) {
        let latDelta = min(max(region.span.latitudeDelta * factor, 0.0008), 80.0)
        let lonDelta = min(max(region.span.longitudeDelta * factor, 0.0008), 100.0)
        region = MKCoordinateRegion(
            center: region.center,
            span: MKCoordinateSpan(latitudeDelta: latDelta, longitudeDelta: lonDelta)
        )
    }

    func focusOnTarget() {
        if let lat = targetLat, let lon = targetLon {
            let span = min(max(region.span.latitudeDelta, 0.008), 0.12)
            centerMap(lat: lat, lon: lon, span: span)
        } else if let c = deviceCoordinate {
            centerMap(lat: c.latitude, lon: c.longitude, span: 0.06)
        }
    }

    func toggleMapType() {
        isSatellite.toggle()
    }

    func toggleLock() {
        isLocked.toggle()
        if localSimulating { persistSimState() }
        errorMessage = ""
        noticeMessage = isLocked ? "已锁定定位，防止误触；要再改先点锁图标解锁" : "已解锁定位"
    }

    func clearSearch() {
        searchQuery = ""
        searchHits = []
        errorMessage = ""
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    func searchPlaces() async {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            searchHits = []
            return
        }
        guard !searching else { return }
        dismissKeyboard()
        searching = true
        errorMessage = ""
        noticeMessage = ""
        searchHits = []
        let hits = await PlaceSearchService.shared.search(q)
        searching = false
        searchHits = hits
        if let first = hits.first {
            setTarget(lat: first.lat, lon: first.lon, name: first.name, moveMap: true, span: 0.06)
            noticeMessage = "找到 \(hits.count) 个结果，已选第一条；点「改到此处」才会改 iPhone"
        } else {
            noticeMessage = "没有搜到「\(q)」，可直接在地图上点选，或换个关键词"
        }
    }

    func chooseHit(_ hit: PlaceHit) {
        dismissKeyboard()
        setTarget(lat: hit.lat, lon: hit.lon, name: hit.name, moveMap: true, span: 0.06)
        searchHits = []
        errorMessage = ""
        noticeMessage = "目标已设为「\(hit.name)」，点「改到此处」才会改 iPhone"
    }

    func pickMap(lat: Double, lon: Double) {
        dismissKeyboard()
        setTarget(lat: lat, lon: lon, name: "地图选点", moveMap: false, span: 0.06)
        searchHits = []
        errorMessage = ""
        noticeMessage = "已在地图上选点；点「改到此处」才会改 iPhone"
    }

    func setManualCoordinate(latText: String, lonText: String) -> Bool {
        let latRaw = latText.trimmingCharacters(in: .whitespacesAndNewlines)
        let lonRaw = lonText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lat = Double(latRaw), let lon = Double(lonRaw) else {
            errorMessage = "纬度、经度请输入数字"
            return false
        }
        guard lat >= -90, lat <= 90, lon >= -180, lon <= 180 else {
            errorMessage = "坐标超出范围：纬度 -90~90，经度 -180~180"
            return false
        }
        setTarget(lat: lat, lon: lon, name: String(format: "坐标 %.5f, %.5f", lat, lon), moveMap: true, span: 0.02)
        errorMessage = ""
        noticeMessage = "已设置精确坐标；点「改到此处」才会改 iPhone"
        return true
    }

    private func setTarget(lat: Double, lon: Double, name: String, moveMap: Bool, span: Double) {
        targetLat = lat
        targetLon = lon
        targetName = name
        latText = String(format: "%.6f", lat)
        lonText = String(format: "%.6f", lon)
        targetEdited = true
        if moveMap {
            centerMap(lat: lat, lon: lon, span: span)
        }
    }

    func fillPlace(_ place: CloudPlace) {
        setTarget(lat: place.lat, lon: place.lon, name: place.name, moveMap: true, span: 0.04)
        searchHits = []
        errorMessage = ""
        noticeMessage = "已选收藏「\(place.name)」，点「改到此处」才会改 iPhone"
    }

    func randomFly() async {
        errorMessage = ""
        noticeMessage = ""
        guard !isLocked else {
            errorMessage = "定位已锁定，请先点锁图标解锁"
            return
        }
        guard selectedDevice != nil else {
            errorMessage = "还没有可用的 iPhone，请先登录或完成本机配对"
            return
        }
        guard !busy else { return }
        let city = PlaceSearchService.shared.randomCity()
        let lat = min(max(city.lat + Double.random(in: -0.03...0.03), -85), 85)
        let lon = min(max(city.lon + Double.random(in: -0.03...0.03), -179), 179)
        setTarget(lat: lat, lon: lon, name: "\(city.name) · 随机", moveMap: true, span: 0.06)
        searchHits = []
        await applyLocation()
        if errorMessage.isEmpty {
            noticeMessage = "随机飞到「\(city.name)」，已发给电脑端并自动锁定"
        }
    }

    func applyLocation() async {
        errorMessage = ""
        noticeMessage = ""
        guard !isLocked else {
            errorMessage = "定位已锁定，请先点锁图标解锁"
            return
        }
        guard selectedDevice != nil else {
            errorMessage = "还没有可用的 iPhone，请先登录或完成本机配对"
            return
        }
        guard let lat = targetLat, let lon = targetLon else {
            errorMessage = "请先搜索地点、点地图选点，或填写精确坐标"
            return
        }
        guard lat >= -90, lat <= 90, lon >= -180, lon <= 180 else {
            errorMessage = "坐标超出范围：纬度 -90~90，经度 -180~180"
            return
        }
        guard !busy else { return }
        busy = true
        let title = targetTitle
        if localMode {
            do {
                try await Reloc2Controller.shared.save(lat: lat, lon: lon)
                targetEdited = false
                isLocked = true
                localSimulating = true
                localLat = lat
                localLon = lon
                persistSimState()
                relocConfirmed = true
                relocNeedsRefresh = false
                reloc2ChannelText = "已下发电脑端"
                noticeMessage = "已把位置发给电脑端：\(title)（保持 USB 连接，几秒内生效）"
                await syncCloudSelf(force: true)
                // 不再拉起小火箭：电脑端定位桥通过 USB 的 DVT 通道直接落位
            } catch {
                errorMessage = error.localizedDescription
            }
            busy = false
            return
        }
        do {
            try await APIClient.shared.setLocation(deviceID: selectedDevice!.id, lat: lat, lon: lon)
            targetEdited = false
            isLocked = true
            noticeMessage = "已下发「\(title)」，等待桌面桥执行并自动锁定…"
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            await refresh(silent: true)
        } catch {
            errorMessage = error.localizedDescription
        }
        busy = false
    }

    func restoreRealLocation() async {
        errorMessage = ""
        noticeMessage = ""
        guard !isLocked else {
            errorMessage = "定位已锁定，请先点锁图标解锁"
            return
        }
        guard selectedDevice != nil else {
            errorMessage = "还没有可用的 iPhone，请先登录或完成本机配对"
            return
        }
        guard !busy else { return }
        busy = true
        if localMode {
            do {
                try await Reloc2Controller.shared.clear()
                resetTargetAfterRestore()
                localSimulating = false
                localLat = nil
                localLon = nil
                clearPersistedSimState()
                isLocked = false
                relocConfirmed = false
                reloc2ChannelText = "定位通道待命"
                syncRelocState()
                noticeMessage = "已发送恢复真实定位到电脑端，几秒内切回真实位置"
                await syncCloudSelf(force: true)
            } catch {
                errorMessage = error.localizedDescription
            }
            busy = false
            return
        }
        do {
            try await APIClient.shared.clearLocation(deviceID: selectedDevice!.id)
            resetTargetAfterRestore()
            noticeMessage = "已下发恢复真实定位，等待桌面桥执行…"
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            await refresh(silent: true)
        } catch {
            errorMessage = error.localizedDescription
        }
        busy = false
    }

    private func resetTargetAfterRestore() {
        targetEdited = false
        targetLat = nil
        targetLon = nil
        targetName = ""
        latText = ""
        lonText = ""
        searchHits = []
    }

    func saveFavorite(name: String) async {
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32))
        guard let lat = targetLat, let lon = targetLon else {
            errorMessage = "请先选择目标位置再收藏"
            return
        }
        guard !trimmed.isEmpty else {
            errorMessage = "收藏名不能为空"
            return
        }
        guard !savingFavorite else { return }
        savingFavorite = true
        errorMessage = ""
        if APIClient.shared.isLoggedIn {
            do {
                cloudPlaces = try await APIClient.shared.addPlace(name: trimmed, lat: lat, lon: lon)
                noticeMessage = "已加入收藏「\(trimmed)」"
            } catch {
                errorMessage = error.localizedDescription
            }
        } else {
            // 未登录也能收藏：存在本机，不依赖云端账号。
            let place = CloudPlace(
                id: "local-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                name: trimmed, lat: lat, lon: lon)
            localPlaces.append(place)
            persistLocalPlaces()
            noticeMessage = "已加入本机收藏「\(trimmed)」"
        }
        savingFavorite = false
    }

    func deleteFavorite(_ place: CloudPlace) async {
        guard !savingFavorite else { return }
        savingFavorite = true
        errorMessage = ""
        if place.id.hasPrefix("local-") {
            localPlaces.removeAll { $0.id == place.id }
            persistLocalPlaces()
            noticeMessage = "已删除收藏「\(place.name)」"
        } else if APIClient.shared.isLoggedIn {
            do {
                cloudPlaces = try await APIClient.shared.removePlace(id: place.id)
                noticeMessage = "已删除收藏「\(place.name)」"
            } catch {
                errorMessage = error.localizedDescription
            }
        } else {
            cloudPlaces.removeAll { $0.id == place.id }
            noticeMessage = "已删除收藏「\(place.name)」"
        }
        savingFavorite = false
    }
}