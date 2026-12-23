import Foundation
import SwiftUI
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
    @Published var places: [CloudPlace] = []
    @Published var selectedID: String?

    @Published var latText: String = ""
    @Published var lonText: String = ""

    @Published var region = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 39.9042, longitude: 116.4074),
        span: MKCoordinateSpan(latitudeDelta: 0.08, longitudeDelta: 0.08)
    )

    @Published var loading: Bool = false
    @Published var busy: Bool = false
    @Published var errorMessage: String = ""
    @Published var noticeMessage: String = ""
    @Published var lastUpdated: Date?

    var fieldsEdited: Bool = false
    private var pollTask: Task<Void, Never>?

    var selectedDevice: CloudDevice? {
        guard let sid = selectedID else { return nil }
        return devices.first { $0.id == sid }
    }

    var pins: [MapPoint] {
        guard let d = selectedDevice, let c = d.coordinate else { return [] }
        return [MapPoint(id: d.id, coordinate: c, title: d.displayName)]
    }

    var selectedStatusText: String {
        guard let d = selectedDevice else { return "未选择设备" }
        if d.online {
            if d.isSimulating { return "在线 · 模拟定位中" }
            return "在线 · 真实定位"
        }
        if d.pending { return "等待桥接执行…" }
        if !d.bridgeOnline { return "离线 · 桌面桥未连接" }
        return "离线 · 请检查 USB 连接"
    }

    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh(silent: true)
                try? await Task.sleep(nanoseconds: 2_000_000_000)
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
        places = []
        selectedID = nil
        password = ""
        errorMessage = ""
        noticeMessage = ""
        fieldsEdited = false
    }

    func refresh(silent: Bool) async {
        guard APIClient.shared.isLoggedIn else {
            loggedIn = false
            return
        }
        do {
            let (ds, ps) = try await APIClient.shared.fetchDevices()
            devices = ds
            places = ps
            lastUpdated = Date()
            if let sid = selectedID, ds.contains(where: { $0.id == sid }) {
                // keep selection
            } else {
                selectedID = ds.first?.id
                fieldsEdited = false
            }
            syncFieldsFromDeviceIfNeeded()
            if !silent { errorMessage = "" }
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

    private func syncFieldsFromDeviceIfNeeded() {
        guard !fieldsEdited, let d = selectedDevice else { return }
        if let p = d.position ?? d.desiredPosition, p.count >= 2 {
            latText = String(format: "%.6f", p[0])
            lonText = String(format: "%.6f", p[1])
            centerMap(lat: p[0], lon: p[1])
        }
    }

    func selectDevice(_ device: CloudDevice) {
        selectedID = device.id
        fieldsEdited = false
        noticeMessage = ""
        if let p = device.position ?? device.desiredPosition, p.count >= 2 {
            latText = String(format: "%.6f", p[0])
            lonText = String(format: "%.6f", p[1])
            centerMap(lat: p[0], lon: p[1])
        }
    }

    func centerMap(lat: Double, lon: Double) {
        region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: lat, longitude: lon),
            span: MKCoordinateSpan(latitudeDelta: 0.06, longitudeDelta: 0.06)
        )
    }

    func fillPlace(_ place: CloudPlace) {
        latText = String(format: "%.6f", place.lat)
        lonText = String(format: "%.6f", place.lon)
        fieldsEdited = true
        noticeMessage = "已填入「\(place.name)」，点「改定位」下发"
        errorMessage = ""
        centerMap(lat: place.lat, lon: place.lon)
    }

    func applyLocation() async {
        errorMessage = ""
        noticeMessage = ""
        guard let device = selectedDevice else {
            errorMessage = "还没有可用的 iPhone，请先在电脑上连接并登录桌面桥"
            return
        }
        guard let lat = Double(latText.trimmingCharacters(in: .whitespaces)), let lon = Double(lonText.trimmingCharacters(in: .whitespaces)) else {
            errorMessage = "纬度、经度请输入数字"
            return
        }
        guard lat >= -90, lat <= 90, lon >= -180, lon <= 180 else {
            errorMessage = "坐标超出范围：纬度 -90~90，经度 -180~180"
            return
        }
        guard !busy else { return }
        busy = true
        do {
            try await APIClient.shared.setLocation(deviceID: device.id, lat: lat, lon: lon)
            noticeMessage = "已下发改定位，等待桌面桥执行…"
            fieldsEdited = false
            centerMap(lat: lat, lon: lon)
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
        guard let device = selectedDevice else {
            errorMessage = "还没有可用的 iPhone，请先在电脑上连接并登录桌面桥"
            return
        }
        guard !busy else { return }
        busy = true
        do {
            try await APIClient.shared.clearLocation(deviceID: device.id)
            noticeMessage = "已下发恢复真实定位，等待桌面桥执行…"
            fieldsEdited = false
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            await refresh(silent: true)
        } catch {
            errorMessage = error.localizedDescription
        }
        busy = false
    }
}