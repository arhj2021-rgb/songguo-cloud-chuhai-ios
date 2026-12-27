import Foundation
import CoreLocation

/// 松果网络 iOS 自签版 —— 本机外设定位引擎。
///
/// 融合 Reukix/Reloc 1.0.7 的 CoreAccessories/iAP2/MFi-v3 + NMEA 注入内核：
/// 不依赖 VPN、不依赖 Shadowrocket、不需要配对文件；纯 5G、关闭 Wi‑Fi 时由本机虚拟 MFi 外设
/// 向 CoreLocation 提供定位。App 被划掉重开后重新点「改到此处」即可再次建立会话。
@MainActor
final class RelocGPSEngine: ObservableObject {
    static let shared = RelocGPSEngine()

    enum EngineError: LocalizedError {
        case mfiMissing
        case notAuthorized

        var errorDescription: String? {
            switch self {
            case .mfiMissing:
                return "内置 MFi 凭据缺失，无法启动本机外设定位"
            case .notAuthorized:
                return "需要定位权限：请在 设置 → 隐私与安全性 → 定位服务 中允许本应用使用定位"
            }
        }
    }

    @Published private(set) var isRunning = false
    @Published private(set) var isConfirmed = false
    @Published private(set) var needsLocationServiceRefresh = false
    @Published private(set) var statusText = "未启动"
    @Published private(set) var logLines: [String] = []
    @Published private(set) var lastFixSummary = ""

    private var session: AccessoryLocationSession?
    private var sessionID = UUID()
    private var keepAlive: BackgroundKeepAlive?
    private var coreLocation: LiveCoreLocationMonitor?
    private var signer: RLMFiSigner?
    private var currentTarget: TargetLocation?
    private var watchdogTask: Task<Void, Never>?
    private var postRefreshRecoveryTask: Task<Void, Never>?
    private var lastAuthStatus: CLAuthorizationStatus?
    private var manualStopping = false

    private var snapshotLinkReady = false
    private var snapshotIdentified = false
    private var snapshotAuthenticated = false
    private var snapshotActiveSentences: Set<UInt16> = []
    private var snapshotPacketsAcknowledged = 0
    private var lastError: String?

    private init() {}

    // MARK: - MFi signer

    private func loadSigner() -> RLMFiSigner? {
        if let signer { return signer }
        let bundle = Bundle.main
        let certURL = bundle.url(forResource: "certificate", withExtension: "p7b", subdirectory: "MFi")
            ?? bundle.url(forResource: "certificate", withExtension: "p7b")
        let keyURL = bundle.url(forResource: "identity", withExtension: "pk8", subdirectory: "MFi")
            ?? bundle.url(forResource: "identity", withExtension: "pk8")
        guard let certURL, let keyURL,
              let certData = try? Data(contentsOf: certURL),
              let keyData = try? Data(contentsOf: keyURL),
              !certData.isEmpty, !keyData.isEmpty else {
            return nil
        }
        signer = try? RLMFiSigner(certificateData: certData, privateKeyData: keyData)
        return signer
    }

    // MARK: - Public control

    /// 开始或更新外设定位。首次远距离改点若被系统 CLNmeaScreener 拦截，
    /// watchdog 会把 needsLocationServiceRefresh 置为 true，由界面提示刷新定位服务。
    func setLocation(latitude: Double, longitude: Double) async throws {
        guard let signer = loadSigner() else {
            statusText = "MFi 凭据缺失"
            throw EngineError.mfiMissing
        }
        let target = TargetLocation(latitude: latitude, longitude: longitude, altitude: 20.0)
        let wasConfirmed = isConfirmed
        currentTarget = target

        if let session, isRunning {
            // 同一会话内移动目标：直接更新 NMEA 目标并重置卡尔曼滤波。
            session.locationBox.set(target)
            session.notifyLocationUpdated(resetKalman: wasConfirmed, burstSeconds: 10.0)
            isConfirmed = false
            needsLocationServiceRefresh = false
            statusText = "目标已更新，正在注入定位…"
            keepAlive?.nudgeLocationSubscription()
            scheduleWatchdog()
            appendLog("target_update \(String(format: "%.5f,%.5f", latitude, longitude))")
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            return
        }

        stopInternal(resetStatus: false)
        currentTarget = target
        startSession(target: target, signer: signer)
        try? await Task.sleep(nanoseconds: 1_200_000_000)
    }

    func stop() {
        manualStopping = true
        watchdogTask?.cancel()
        watchdogTask = nil
        postRefreshRecoveryTask?.cancel()
        postRefreshRecoveryTask = nil
        let active = session
        session = nil
        active?.stop()
        keepAlive?.stop()
        coreLocation?.setExternalFeedActive(false)
        isRunning = false
        isConfirmed = false
        needsLocationServiceRefresh = false
        statusText = "已停止外设定位"
        snapshotActiveSentences = []
        snapshotPacketsAcknowledged = 0
        appendLog("session_stopped")
    }

    private func stopInternal(resetStatus: Bool) {
        manualStopping = true
        watchdogTask?.cancel()
        watchdogTask = nil
        postRefreshRecoveryTask?.cancel()
        postRefreshRecoveryTask = nil
        let active = session
        session = nil
        active?.stop()
        keepAlive?.stop()
        coreLocation?.setExternalFeedActive(false)
        isRunning = false
        isConfirmed = false
        needsLocationServiceRefresh = false
        snapshotLinkReady = false
        snapshotIdentified = false
        snapshotAuthenticated = false
        snapshotActiveSentences = []
        snapshotPacketsAcknowledged = 0
        if resetStatus {
            statusText = "已停止外设定位"
        }
        manualStopping = false
    }

    private func startSession(target: TargetLocation, signer: RLMFiSigner) {
        let id = UUID()
        sessionID = id
        manualStopping = false
        isRunning = true
        isConfirmed = false
        needsLocationServiceRefresh = false
        lastError = nil
        snapshotLinkReady = false
        snapshotIdentified = false
        snapshotAuthenticated = false
        snapshotActiveSentences = []
        snapshotPacketsAcknowledged = 0
        logLines.removeAll()
        statusText = "正在启动本机虚拟外设…"

        if keepAlive == nil {
            let ka = BackgroundKeepAlive()
            ka.onLocationUpdate = { [weak self] location in
                Task { @MainActor in self?.handleLocationUpdate(location) }
            }
            ka.onAuthorizationChange = { [weak self] status, _ in
                Task { @MainActor in self?.handleAuthorizationChange(status) }
            }
            ka.onDiagnostic = { [weak self] event, _ in
                guard event.hasPrefix("keepalive") else { return }
                Task { @MainActor in self?.appendLog("[\(event)]") }
            }
            keepAlive = ka
        }
        if coreLocation == nil {
            let monitor = LiveCoreLocationMonitor()
            monitor.onTelemetryUpdate = { [weak self] telemetry in
                Task { @MainActor in self?.evaluateConfirmation(telemetry) }
            }
            coreLocation = monitor
        }

        keepAlive?.prepareForSession()
        lastAuthStatus = keepAlive?.authorizationStatus
        keepAlive?.onForegroundResume = { [weak self] in
            Task { @MainActor in self?.handleWillEnterForeground() }
        }

        let newSession = AccessoryLocationSession(
            id: id,
            initialLocation: target,
            microJitterEnabled: false,
            trajectoryDriver: nil,
            joystickDriver: nil,
            onEvent: { [weak self] event in
                Task { @MainActor in self?.handleEvent(event, sessionID: id) }
            },
            onSnapshot: { [weak self] snap in
                Task { @MainActor in self?.handleSnapshot(snap, sessionID: id) }
            },
            onAuthenticated: { [weak self] in
                Task { @MainActor in self?.handleAuthenticated(sessionID: id) }
            },
            onLocationRequested: { [weak self] in
                Task { @MainActor in self?.handleLocationRequested(sessionID: id) }
            },
            onLocationStopped: { [weak self] in
                Task { @MainActor in self?.handleLocationStopped(sessionID: id) }
            },
            onSubscriptionRestarted: { [weak self] in
                Task { @MainActor in
                    guard let self, self.sessionID == id else { return }
                    self.keepAlive?.refreshAfterLocationToggle()
                    self.appendLog("location_subscription_restarted")
                }
            },
            onReconnecting: { [weak self] in
                Task { @MainActor in self?.handleReconnecting(sessionID: id) }
            }
        )
        session = newSession
        newSession.start(
            configuration: SessionConfiguration(mode: .send, intervalSeconds: 1.0, durationSeconds: 0),
            mfiSigner: signer
        )
        appendLog("session_start \(String(format: "%.5f,%.5f", target.latitude, target.longitude))")
    }

    // MARK: - Session callbacks

    private func handleEvent(_ event: ProtocolEvent, sessionID id: UUID) {
        guard sessionID == id else { return }
        // 过滤高频 iAP2 message 事件，只保留链路/鉴权/定位订阅等关键节点。
        if event.name == "message" { return }
        appendLog("\(event.name)\(event.isError ? " ❌" : "")")
        switch event.name {
        case "virtual_accessory_published":
            statusText = "虚拟外设已创建，等待系统识别…"
        case "virtual_accessory_detection_confirmed":
            statusText = "系统已识别虚拟外设，正在 MFi 鉴权…"
        case "location_link_acknowledged":
            statusText = "外设链路已确认，等待系统订阅定位…"
        default:
            break
        }
    }

    private func handleSnapshot(_ snap: SessionSnapshot, sessionID id: UUID) {
        guard sessionID == id else { return }
        snapshotLinkReady = snap.linkReady
        snapshotIdentified = snap.identified
        snapshotAuthenticated = snap.authenticated
        snapshotActiveSentences = Set(snap.activeSentences)
        snapshotPacketsAcknowledged = snap.packetsAcknowledged
        if !snap.isRunning {
            if manualStopping { return }
            isRunning = false
            isConfirmed = false
            if let err = snap.lastError, !err.isEmpty {
                lastError = err
                statusText = "外设定位已中止：\(err)"
                appendLog("session_error \(err)")
            } else {
                statusText = "外设定位会话已结束"
            }
        }
    }

    private func handleAuthenticated(sessionID id: UUID) {
        guard sessionID == id, isRunning else { return }
        appendLog("iap2_mfi_authenticated")
        statusText = "外设已鉴权，正在连接系统定位…"
        coreLocation?.setExternalFeedActive(true)
        keepAlive?.activateLocationSubscription(forceRestart: true)
    }

    private func handleLocationRequested(sessionID id: UUID) {
        guard sessionID == id, isRunning else { return }
        needsLocationServiceRefresh = false
        appendLog("location_requested(0xFFFA) active_sentences=\(snapshotActiveSentences.count)")
        if !isConfirmed {
            statusText = "系统已订阅外设定位，正在注入定位数据…"
            session?.triggerFastBurst(seconds: 20.0)
        }
        scheduleWatchdog()
    }

    private func handleLocationStopped(sessionID id: UUID) {
        guard sessionID == id, isRunning else { return }
        appendLog("location_stopped_by_system(0xFFFC)")
        isConfirmed = false
        session?.markCoreLocationConfirmed(false)
        if !needsLocationServiceRefresh {
            statusText = "系统暂停了定位订阅，正在自动恢复…"
        }
        // 系统关闭再打开定位服务后会产生一次 0xFFFC -> 0xFFFA；短暂延迟后轻推恢复订阅。
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, self.sessionID == id, self.isRunning, !self.isConfirmed else { return }
            self.keepAlive?.nudgeLocationSubscription()
            self.appendLog("auto_subscription_recovery_nudge")
        }
    }

    private func handleReconnecting(sessionID id: UUID) {
        guard sessionID == id, isRunning else { return }
        statusText = "外设连接波动，正在自动重连…"
        keepAlive?.beginTransientBackgroundBridge(reason: "Songguo.Reloc.Reconnect")
    }

    private func handleAuthorizationChange(_ status: CLAuthorizationStatus) {
        guard isRunning else { return }
        let previous = lastAuthStatus
        lastAuthStatus = status
        appendLog("cl_auth=\(status.rawValue)")
        if status == .denied || status == .restricted {
            statusText = "定位权限被拒绝：请到 设置 → 隐私与安全性 → 定位服务 允许本应用"
            needsLocationServiceRefresh = false
        } else if status == .authorizedWhenInUse || status == .authorizedAlways {
            let recovered = (previous == .denied || previous == .restricted)
            if recovered {
                // 系统定位服务“关闭→重新打开”后，locationd 需要重新订阅虚拟外设。
                appendLog("cl_auth_recovered_retry")
                keepAlive?.refreshAfterLocationToggle()
                session?.wakeForImmediateReconnect()
                session?.triggerFastBurst(seconds: 25.0)
                keepAlive?.nudgeLocationSubscription()
                statusText = "定位服务已重新打开，正在恢复外设定位…"
                schedulePostRefreshRecovery()
            } else if !isConfirmed && snapshotActiveSentences.isEmpty {
                statusText = "已获得定位权限，等待系统订阅外设定位…"
            }
        }
    }

    private func handleWillEnterForeground() {
        guard isRunning, !isConfirmed else { return }
        appendLog("app_foreground_retry")
        keepAlive?.refreshAfterLocationToggle()
        session?.wakeForImmediateReconnect()
        session?.triggerFastBurst(seconds: 20.0)
        keepAlive?.nudgeLocationSubscription()
        schedulePostRefreshRecovery()
    }

    /// 定位服务关闭再打开后，按原版 Reloc 的恢复节奏逐级重试：
    /// 重新激活后台定位会话 → 加强 NMEA 注入 → 重建 iAP2 链路，仍不成功则重新显示刷新提示。
    private func schedulePostRefreshRecovery() {
        postRefreshRecoveryTask?.cancel()
        let id = sessionID
        postRefreshRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self, self.sessionID == id, self.isRunning, !self.isConfirmed else { return }
            self.appendLog("post_refresh_nudge")
            self.keepAlive?.refreshAfterLocationToggle()
            self.keepAlive?.nudgeLocationSubscription()

            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, self.sessionID == id, self.isRunning, !self.isConfirmed else { return }
            self.appendLog("post_refresh_burst")
            self.session?.triggerFastBurst(seconds: 20.0)
            self.keepAlive?.nudgeLocationSubscription()

            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, self.sessionID == id, self.isRunning, !self.isConfirmed else { return }
            self.appendLog("post_refresh_reconnect")
            self.session?.requestLinkReconnect(reason: "post_refresh_retry")
            self.keepAlive?.nudgeLocationSubscription()

            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, self.sessionID == id, self.isRunning, !self.isConfirmed else { return }
            self.needsLocationServiceRefresh = true
            self.statusText = "需要刷新定位服务：设置 → 隐私与安全性 → 定位服务，关闭约 18 秒后再打开"
            self.appendLog("post_refresh_still_blocked")
        }
    }

    private func handleLocationUpdate(_ location: CLLocation) {
        coreLocation?.ingestExternalLocation(location, publishToUI: true)
    }

    // MARK: - CoreLocation confirmation

    private func evaluateConfirmation(_ telemetry: LiveLocationTelemetry) {
        guard isRunning, let target = currentTarget else {
            return
        }
        if telemetry.isProducedByAccessory == false {
            // 内部真实定位：留给停用时做平滑回退，不当作外设定位成功。
            session?.setFallbackRealLocation(
                TargetLocation(latitude: telemetry.latitude, longitude: telemetry.longitude, altitude: telemetry.altitude)
            )
            if !isConfirmed {
                statusText = "等待外设定位生效（当前仍是系统真实定位）…"
            }
            return
        }
        guard telemetry.isProducedByAccessory == true else { return }

        let distance = Self.distanceMeters(
            lat1: telemetry.latitude, lon1: telemetry.longitude,
            lat2: target.latitude, lon2: target.longitude
        )
        let isFreshFix = abs(telemetry.timestamp.timeIntervalSinceNow) < 10.0
        let hasActiveSentences = !snapshotActiveSentences.isEmpty
        let hasFreshPackets = isConfirmed || snapshotPacketsAcknowledged >= 2
        let confirmed = hasActiveSentences && hasFreshPackets && isFreshFix && distance < 80.0

        let fixText = String(
            format: "%.5f,%.5f ±%.0fm accessory=%d simulated=%d dist=%.0fm",
            telemetry.latitude, telemetry.longitude, telemetry.horizontalAccuracy,
            telemetry.isProducedByAccessory == true ? 1 : 0,
            telemetry.isSimulatedBySoftware == true ? 1 : 0,
            distance
        )
        if confirmed && !isConfirmed {
            isConfirmed = true
            needsLocationServiceRefresh = false
            watchdogTask?.cancel()
            watchdogTask = nil
            postRefreshRecoveryTask?.cancel()
            postRefreshRecoveryTask = nil
            session?.markCoreLocationConfirmed(true)
            keepAlive?.endTransientBackgroundBridge()
            statusText = "外设定位已生效 ✓"
            lastFixSummary = fixText
            appendLog("accessory_location_confirmed \(fixText)")
        } else if !confirmed && isConfirmed && telemetry.isProducedByAccessory != true {
            isConfirmed = false
            session?.markCoreLocationConfirmed(false)
            statusText = "外设定位信号被系统接管，正在重新注入…"
            session?.triggerFastBurst(seconds: 15.0)
            scheduleWatchdog()
        } else if isConfirmed {
            lastFixSummary = fixText
        }
    }

    private func scheduleWatchdog() {
        watchdogTask?.cancel()
        let id = sessionID
        watchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self, self.sessionID == id, self.isRunning else { return }
            if !self.isConfirmed {
                self.session?.triggerFastBurst(seconds: 12.0)
                self.keepAlive?.nudgeLocationSubscription()
                self.appendLog("lock_watchdog_nudge_1")
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, self.sessionID == id, self.isRunning else { return }
            if !self.isConfirmed {
                self.session?.triggerFastBurst(seconds: 10.0)
                self.keepAlive?.nudgeLocationSubscription()
                self.appendLog("lock_watchdog_nudge_2")
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, self.sessionID == id, self.isRunning else { return }
            if !self.isConfirmed {
                self.needsLocationServiceRefresh = true
                self.keepAlive?.beginTransientBackgroundBridge(reason: "Songguo.LocationRefresh")
                self.statusText = "需要刷新定位服务：设置 → 隐私与安全性 → 定位服务，关闭约 18 秒后再打开"
                self.appendLog("needs_location_service_refresh")
            }
        }
    }

    // MARK: - Diagnostics

    func diagnosticReport() -> String {
        var lines: [String] = []
        lines.append("本机外设定位引擎（Reloc 1.0.7 内核）")
        if let signer = loadSigner() {
            lines.append("✅ MFi 凭据已内置（证书 \(signer.certificateCount) 张，\(signer.leafSubjectSummary)）")
        } else {
            lines.append("❌ 未找到内置 MFi 凭据（MFi/certificate.p7b、MFi/identity.pk8）")
        }
        if isRunning {
            lines.append("✅ 外设定位会话运行中（链路 \(snapshotLinkReady ? "✓" : "…") · 鉴权 \(snapshotAuthenticated ? "✓" : "…") · 订阅 \(snapshotActiveSentences.count) 条 · 已确认包 \(snapshotPacketsAcknowledged)）")
            if isConfirmed {
                lines.append("✅ 外设定位已生效：CoreLocation 返回 isProducedByAccessory=true")
            } else if needsLocationServiceRefresh {
                lines.append("⚠️ 等待刷新定位服务：设置 → 隐私与安全性 → 定位服务 关闭约 18 秒后再打开")
            } else {
                lines.append("⏳ 外设定位启动中，等待系统确认…")
            }
            if !lastFixSummary.isEmpty { lines.append("定位：\(lastFixSummary)") }
        } else {
            lines.append("ℹ️ 外设定位未启动，点「改到此处」自动启动")
            if let lastError { lines.append("上次错误：\(lastError)") }
        }
        if !logLines.isEmpty {
            lines.append("最近事件：\n" + logLines.suffix(8).joined(separator: "\n"))
        }
        lines.append("ℹ️ 不依赖 Shadowrocket / 配对文件，纯 5G、关闭 Wi‑Fi 可用")
        return lines.joined(separator: "\n")
    }

    private func appendLog(_ line: String) {
        logLines.append(line)
        if logLines.count > 160 {
            logLines.removeFirst(logLines.count - 160)
        }
    }

    private static func distanceMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let r = 6_371_000.0
        let p1 = lat1 * .pi / 180.0
        let p2 = lat2 * .pi / 180.0
        let dp = (lat2 - lat1) * .pi / 180.0
        let dl = (lon2 - lon1) * .pi / 180.0
        let a = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        return 2 * r * atan2(sqrt(a), sqrt(1 - a))
    }
}
