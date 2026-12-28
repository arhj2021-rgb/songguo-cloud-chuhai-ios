import Foundation
import CoreLocation
import UIKit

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
    /// 最近一次系统真实定位与目标点的距离，用于识别远距离改点并切换飞行模式引导。
    private var targetDistanceFromReal: Double?
    private var isDistantJump: Bool { (targetDistanceFromReal ?? 0) > 7_000 }
    private var watchdogTask: Task<Void, Never>?
    private var postRefreshRecoveryTask: Task<Void, Never>?
    private var refreshCountdownTask: Task<Void, Never>?
    private var locationStopDebounceTask: Task<Void, Never>?
    private var pendingSettingsJumpTask: Task<Void, Never>?
    private var lastAuthStatus: CLAuthorizationStatus?
    private var manualStopping = false
    private var isLocationRefreshGuideActive = false
    private var locationRefreshSawDisabled = false
    private var locationRefreshRetryCount = 0
    private var lastTelemetryLogAt: TimeInterval = 0
    private static let refreshCountdownSeconds = 18
    private static let logTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var snapshotLinkReady = false
    private var snapshotIdentified = false
    private var snapshotAuthenticated = false
    private var snapshotActiveSentences: Set<UInt16> = []
    private var snapshotPacketsAcknowledged = 0
    private var lastError: String?

    private init() {
        LocationRefreshPresenter.shared.onGuideClosed = { [weak self] in
            Task { @MainActor in
                self?.handleRefreshGuideClosed()
            }
        }
    }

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
            appendLog("target_update \(String(format: "%.5f,%.5f", latitude, longitude)) wasConfirmed=\(wasConfirmed ? 1 : 0)")
            lastTelemetryLogAt = 0
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            return
        }

        stopInternal(resetStatus: false)
        currentTarget = target
        startSession(target: target, signer: signer)
        targetDistanceFromReal = nil
        try? await Task.sleep(nanoseconds: 1_200_000_000)
    }

    func stop() {
        manualStopping = true
        cancelRefreshGuideTasks()
        teardownRefreshGuide()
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
        targetDistanceFromReal = nil
        statusText = "已停止外设定位"
        snapshotActiveSentences = []
        snapshotPacketsAcknowledged = 0
        appendLog("session_stopped")
    }

    private func stopInternal(resetStatus: Bool) {
        manualStopping = true
        cancelRefreshGuideTasks()
        teardownRefreshGuide()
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
        targetDistanceFromReal = nil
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

    private func cancelRefreshGuideTasks() {
        refreshCountdownTask?.cancel()
        refreshCountdownTask = nil
        locationStopDebounceTask?.cancel()
        locationStopDebounceTask = nil
        pendingSettingsJumpTask?.cancel()
        pendingSettingsJumpTask = nil
    }

    private func teardownRefreshGuide() {
        LocationRefreshPresenter.shared.teardown()
        isLocationRefreshGuideActive = false
        locationRefreshSawDisabled = false
        locationRefreshRetryCount = 0
    }

    private func startSession(target: TargetLocation, signer: RLMFiSigner) {
        let id = UUID()
        sessionID = id
        manualStopping = false
        isRunning = true
        isConfirmed = false
        needsLocationServiceRefresh = false
        targetDistanceFromReal = nil
        lastError = nil
        snapshotLinkReady = false
        snapshotIdentified = false
        snapshotAuthenticated = false
        snapshotActiveSentences = []
        snapshotPacketsAcknowledged = 0
        lastTelemetryLogAt = 0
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
        if isLocationRefreshGuideActive {
            if locationRefreshSawDisabled {
                refreshCountdownTask?.cancel()
                refreshCountdownTask = nil
                LocationRefreshPresenter.shared.updateLocationRefresh(
                    step: 3,
                    headline: L10n.tr("pip.step3.subscribed.headline"),
                    subtitle: L10n.tr("pip.step3.subscribed.subtitle")
                )
                session?.triggerFastBurst(seconds: 25.0)
                statusText = "系统已重新订阅外设定位，正在等待生效…"
                scheduleGuidePostRefreshRecoveryWatchdog()
            }
            return
        }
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
        if isLocationRefreshGuideActive {
            guard !locationRefreshSawDisabled else { return }
            locationStopDebounceTask?.cancel()
            locationStopDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard !Task.isCancelled, let self, self.isLocationRefreshGuideActive,
                      !self.locationRefreshSawDisabled, self.isRunning,
                      self.snapshotActiveSentences.isEmpty else { return }
                self.locationRefreshSawDisabled = true
                self.startLocationRefreshCountdown()
            }
            return
        }
        if !needsLocationServiceRefresh {
            statusText = "系统暂停了定位订阅，正在自动恢复…"
        }
        // 系统关闭再打开定位服务后会产生一次 0xFFFC -> 0xFFFA；短暂延迟后轻推恢复订阅。
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, self.sessionID == id, self.isRunning, !self.isConfirmed,
                  !self.isLocationRefreshGuideActive else { return }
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

        if isLocationRefreshGuideActive {
            if status == .denied || status == .restricted {
                locationStopDebounceTask?.cancel()
                locationStopDebounceTask = nil
                if !locationRefreshSawDisabled {
                    locationRefreshSawDisabled = true
                    startLocationRefreshCountdown()
                }
            } else if locationRefreshSawDisabled,
                      let previous,
                      (previous == .denied || previous == .restricted),
                      (status == .authorizedAlways || status == .authorizedWhenInUse) {
                refreshCountdownTask?.cancel()
                refreshCountdownTask = nil
                LocationRefreshPresenter.shared.updateLocationRefresh(
                    step: 3,
                    headline: L10n.tr("pip.step3.reopened.headline"),
                    subtitle: L10n.tr("pip.step3.reopened.subtitle")
                )
                session?.triggerFastBurst(seconds: 25.0)
                statusText = "定位服务已重新打开，正在恢复外设定位…"
                appendLog("refresh_guide_location_reopened")
                scheduleGuidePostRefreshRecoveryWatchdog()
            }
            return
        }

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
        guard isRunning else { return }
        if isLocationRefreshGuideActive {
            session?.wakeForImmediateReconnect()
            if !LocationRefreshPresenter.shared.isActive {
                handleRefreshGuideClosed()
            }
            return
        }
        guard !isConfirmed else { return }
        if needsLocationServiceRefresh {
            appendLog("app_foreground_launch_refresh_guide")
            launchLocationRefreshGuide()
            return
        }
        appendLog("app_foreground_retry")
        keepAlive?.refreshAfterLocationToggle()
        session?.wakeForImmediateReconnect()
        session?.triggerFastBurst(seconds: 20.0)
        keepAlive?.nudgeLocationSubscription()
        schedulePostRefreshRecovery()
    }

    private func launchLocationRefreshGuide() {
        guard isRunning, !isConfirmed, !isLocationRefreshGuideActive else { return }
        watchdogTask?.cancel()
        watchdogTask = nil
        postRefreshRecoveryTask?.cancel()
        postRefreshRecoveryTask = nil
        locationStopDebounceTask?.cancel()
        locationStopDebounceTask = nil
        keepAlive?.beginTransientBackgroundBridge(reason: "Songguo.LocationRefresh")
        isLocationRefreshGuideActive = true
        locationRefreshSawDisabled = false
        locationRefreshRetryCount = 0
        lastAuthStatus = keepAlive?.authorizationStatus
        needsLocationServiceRefresh = true
        let distant = isDistantJump || locationRefreshRetryCount > 0
        let guideSeconds = distant ? max(25, Self.refreshCountdownSeconds) : Self.refreshCountdownSeconds
        LocationRefreshPresenter.shared.startLocationRefreshGuide(
            countdownSeconds: guideSeconds,
            isDistant: distant
        )
        session?.triggerFastBurst(seconds: max(60.0, Double(guideSeconds) + 40.0))
        statusText = distant
            ? "正在引导远距离刷新：先开飞行模式并彻底关闭 Wi‑Fi，再按画中画倒计时操作"
            : "正在引导刷新定位服务：请按画中画倒计时操作"
        appendLog("location_refresh_guide_started")
        pendingSettingsJumpTask?.cancel()
        pendingSettingsJumpTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled, let self, self.isLocationRefreshGuideActive, self.isRunning else { return }
            self.openLocationServicesSettings()
        }
    }

    private func handleRefreshGuideClosed() {
        let wasGuide = isLocationRefreshGuideActive
        isLocationRefreshGuideActive = false
        locationRefreshSawDisabled = false
        refreshCountdownTask?.cancel()
        refreshCountdownTask = nil
        locationStopDebounceTask?.cancel()
        locationStopDebounceTask = nil
        pendingSettingsJumpTask?.cancel()
        pendingSettingsJumpTask = nil
        postRefreshRecoveryTask?.cancel()
        postRefreshRecoveryTask = nil
        guard wasGuide, isRunning else { return }
        keepAlive?.endTransientBackgroundBridge()
        if isConfirmed { return }
        if snapshotActiveSentences.isEmpty {
            keepAlive?.refreshAfterLocationToggle()
            keepAlive?.nudgeLocationSubscription()
            session?.wakeForImmediateReconnect()
            session?.triggerFastBurst(seconds: 15.0)
            statusText = "画中画已关闭，正在重新连接外设定位…"
            appendLog("refresh_guide_closed_resubscribe")
        } else {
            keepAlive?.nudgeLocationSubscription()
            statusText = "画中画已关闭，等待系统确认定位…"
            appendLog("refresh_guide_closed_nudge")
        }
        scheduleWatchdog()
    }

    private func startLocationRefreshCountdown() {
        refreshCountdownTask?.cancel()
        postRefreshRecoveryTask?.cancel()
        postRefreshRecoveryTask = nil
        keepAlive?.beginTransientBackgroundBridge(reason: "Songguo.LocationRefreshCountdown")
        let baseCountdown = isDistantJump ? max(25, Self.refreshCountdownSeconds) : Self.refreshCountdownSeconds
        let rawCountdown = locationRefreshRetryCount > 0 ? max(baseCountdown, 25) : baseCountdown
        let countdownTotal = max(5, min(30, rawCountdown))
        statusText = "定位服务已关闭，请等待倒计时结束后重新打开"
        appendLog("refresh_guide_countdown_started seconds=\(countdownTotal)")
        refreshCountdownTask = Task { @MainActor [weak self] in
            for remaining in stride(from: countdownTotal, through: 1, by: -1) {
                guard !Task.isCancelled, let self, self.isLocationRefreshGuideActive else { return }
                LocationRefreshPresenter.shared.updateLocationRefresh(
                    step: 2,
                    headline: L10n.tr("pip.step2.headline"),
                    subtitle: L10n.tr("pip.step2.subtitle"),
                    countdown: remaining
                )
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard !Task.isCancelled, let self, self.isLocationRefreshGuideActive else { return }
            LocationRefreshPresenter.shared.updateLocationRefresh(
                step: 3,
                headline: L10n.tr("pip.step3.enable.headline"),
                subtitle: L10n.tr("pip.step3.enable.subtitle"),
                countdown: 0
            )
            self.statusText = "倒计时结束，请重新打开定位服务"
            self.appendLog("refresh_guide_countdown_finished")
        }
    }

    private func openLocationServicesSettings() {
        // 实测 iOS 27.3：`prefs:root` 与 `App-Prefs:root` 都会回到设置上次停留的 App 列表页，
        // 无法直达定位服务；系统限制无法绕过，保留 prefs 优先并在 PiP 文案中提示点左上角返回设置首页。
        let candidates = [
            "prefs:root=Privacy&path=LOCATION",
            "App-Prefs:root=Privacy&path=LOCATION",
            "App-Prefs:Privacy&path=LOCATION",
            UIApplication.openSettingsURLString
        ]
        openFirstSupportedURL(candidates)
    }

    private func openFirstSupportedURL(_ strings: [String], index: Int = 0) {
        guard index < strings.count, let url = URL(string: strings[index]) else { return }
        UIApplication.shared.open(url, options: [:]) { [weak self] success in
            if !success {
                Task { @MainActor in
                    self?.openFirstSupportedURL(strings, index: index + 1)
                }
            }
        }
    }

    /// 定位服务关闭再打开后，按原版 Reloc 的恢复节奏逐级重试（非 PiP 引导路径）：
    /// 重新激活后台定位会话 → 加强 NMEA 注入 → 重建 iAP2 链路，仍不成功则重新显示刷新提示。
    private func schedulePostRefreshRecovery() {
        postRefreshRecoveryTask?.cancel()
        let id = sessionID
        postRefreshRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self, self.sessionID == id, self.isRunning, !self.isConfirmed,
                  !self.isLocationRefreshGuideActive else { return }
            self.appendLog("post_refresh_nudge")
            self.keepAlive?.refreshAfterLocationToggle()
            self.keepAlive?.nudgeLocationSubscription()

            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, self.sessionID == id, self.isRunning, !self.isConfirmed,
                  !self.isLocationRefreshGuideActive else { return }
            self.appendLog("post_refresh_burst")
            self.session?.triggerFastBurst(seconds: 20.0)
            self.keepAlive?.nudgeLocationSubscription()

            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, self.sessionID == id, self.isRunning, !self.isConfirmed,
                  !self.isLocationRefreshGuideActive else { return }
            self.appendLog("post_refresh_reconnect")
            self.session?.requestLinkReconnect(reason: "post_refresh_retry")
            self.keepAlive?.nudgeLocationSubscription()

            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, self.sessionID == id, self.isRunning, !self.isConfirmed,
                  !self.isLocationRefreshGuideActive else { return }
            self.needsLocationServiceRefresh = true
            self.statusText = "需要刷新定位服务：先开飞行模式并彻底关闭 Wi‑Fi，再到 设置 → 隐私与安全性 → 定位服务 关闭约 18–25 秒后再打开"
            self.appendLog("post_refresh_still_blocked")
            if UIApplication.shared.applicationState == .active {
                self.appendLog("post_refresh_relaunch_guide")
                self.launchLocationRefreshGuide()
            }
        }
    }

    /// PiP 引导期间，定位服务重新打开后的恢复看门狗（对齐原版 Reloc 2.5/4.5/7/12 秒节奏）。
    private func scheduleGuidePostRefreshRecoveryWatchdog() {
        postRefreshRecoveryTask?.cancel()
        let id = sessionID
        postRefreshRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self, self.sessionID == id, self.isRunning,
                  self.isLocationRefreshGuideActive, !self.isConfirmed else { return }
            if self.snapshotActiveSentences.isEmpty {
                self.appendLog("post_refresh_wake_subscription")
                self.keepAlive?.refreshAfterLocationToggle()
                self.keepAlive?.nudgeLocationSubscription()
            }

            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, self.sessionID == id, self.isRunning,
                  self.isLocationRefreshGuideActive, !self.isConfirmed else { return }
            self.session?.triggerFastBurst(seconds: 20.0)
            self.keepAlive?.nudgeLocationSubscription()

            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, self.sessionID == id, self.isRunning,
                  self.isLocationRefreshGuideActive, !self.isConfirmed else { return }
            if self.snapshotActiveSentences.isEmpty {
                self.appendLog("post_refresh_soft_reconnect")
                self.session?.requestLinkReconnect(reason: "post_refresh_sub_timeout")
                self.keepAlive?.nudgeLocationSubscription()
            } else {
                self.session?.triggerFastBurst(seconds: 15.0)
                self.keepAlive?.nudgeLocationSubscription()
            }

            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, self.sessionID == id, self.isRunning,
                  self.isLocationRefreshGuideActive, !self.isConfirmed else { return }
            self.locationRefreshRetryCount += 1
            self.locationRefreshSawDisabled = false
            self.needsLocationServiceRefresh = true
            let nextSecs = min(30, max(Self.refreshCountdownSeconds, 25))
            LocationRefreshPresenter.shared.updateLocationRefresh(
                step: 1,
                headline: L10n.tr("pip.step3.retry_longer.headline"),
                subtitle: L10n.format("pip.step3.retry_longer.subtitle", nextSecs)
            )
            self.statusText = "还需要再刷新一次定位服务：请保持飞行模式并彻底关闭 Wi‑Fi，按画中画提示再关闭 \(nextSecs) 秒后打开"
            self.appendLog("post_refresh_retry_longer next=\(nextSecs)")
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
        if telemetry.isProducedByAccessory != true {
            let lostConfirmed = isConfirmed
            if lostConfirmed {
                // 系统真实定位重新压过外设（常见于亮屏/恢复网络后的重校验）：必须立即撤销“已生效”，
                // 否则界面一直显示生效、实际系统已回弹。远距离改点需要重新按飞行模式流程刷新定位服务。
                isConfirmed = false
                needsLocationServiceRefresh = true
                watchdogTask?.cancel()
                watchdogTask = nil
                postRefreshRecoveryTask?.cancel()
                postRefreshRecoveryTask = nil
                session?.markCoreLocationConfirmed(false)
                statusText = "外设定位被系统真实定位拉回：请保持飞行模式并彻底关闭 Wi‑Fi，按提示刷新定位服务"
                appendLog("accessory_taken_over_by_internal_location")
                session?.triggerFastBurst(seconds: 15.0)
            }
            if let target = currentTarget {
                targetDistanceFromReal = Self.distanceMeters(
                    lat1: telemetry.latitude, lon1: telemetry.longitude,
                    lat2: target.latitude, lon2: target.longitude
                )
            }
            // 内部真实定位：留给停用时做平滑回退，不当作外设定位成功。
            session?.setFallbackRealLocation(
                TargetLocation(latitude: telemetry.latitude, longitude: telemetry.longitude, altitude: telemetry.altitude)
            )
            if lostConfirmed {
                if UIApplication.shared.applicationState == .active {
                    launchLocationRefreshGuide()
                }
                return
            }
            if !isConfirmed {
                statusText = "等待外设定位生效（当前仍是系统真实定位）…"
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastTelemetryLogAt >= 2.0 {
                    lastTelemetryLogAt = now
                    appendLog(String(
                        format: "telemetry_internal %.5f,%.5f sim=%d acc=%.0fm active=%d pkts=%d",
                        telemetry.latitude, telemetry.longitude,
                        telemetry.isSimulatedBySoftware == true ? 1 : 0,
                        telemetry.horizontalAccuracy, snapshotActiveSentences.count, snapshotPacketsAcknowledged
                    ))
                }
            }
            return
        }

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
            cancelRefreshGuideTasks()
            if isLocationRefreshGuideActive {
                isLocationRefreshGuideActive = false
                locationRefreshSawDisabled = false
                locationRefreshRetryCount = 0
                LocationRefreshPresenter.shared.finishLocationRefresh(
                    succeeded: true,
                    message: isDistantJump
                        ? L10n.tr("pip.finish.succeeded.far.message")
                        : L10n.tr("pip.finish.succeeded.message")
                )
            }
            session?.markCoreLocationConfirmed(true)
            keepAlive?.endTransientBackgroundBridge()
            statusText = "外设定位已生效 ✓"
            lastFixSummary = fixText
            appendLog("accessory_location_confirmed \(fixText)")
        } else if isConfirmed {
            lastFixSummary = fixText
        } else if !confirmed {
            lastFixSummary = fixText
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastTelemetryLogAt >= 2.0 {
                lastTelemetryLogAt = now
                appendLog(String(
                    format: "telemetry_external_unconfirmed %.5f,%.5f acc=%.0fm dist=%.0fm fresh=%d active=%d pkts=%d",
                    telemetry.latitude, telemetry.longitude, telemetry.horizontalAccuracy,
                    distance, isFreshFix ? 1 : 0, snapshotActiveSentences.count, snapshotPacketsAcknowledged
                ))
            }
        }
    }

    private func scheduleWatchdog() {
        watchdogTask?.cancel()
        let id = sessionID
        watchdogTask = Task { @MainActor [weak self] in
            // 阶段 1（2s）：轻推订阅并加强 NMEA 注入，给系统一次无感接管机会。
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self, self.sessionID == id, self.isRunning else { return }
            if !self.isConfirmed {
                self.session?.triggerFastBurst(seconds: 12.0)
                self.keepAlive?.nudgeLocationSubscription()
                self.appendLog("lock_watchdog_nudge_1")
            }
            // 阶段 2（5s）：再给一次更强的无感注入窗口，避免近距离换点被误判为需要刷新。
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, self.sessionID == id, self.isRunning else { return }
            if !self.isConfirmed {
                self.session?.triggerFastBurst(seconds: 12.0)
                self.keepAlive?.nudgeLocationSubscription()
                self.appendLog("lock_watchdog_nudge_2")
            }
            // 阶段 3（9s）：继续等待系统确认，不打断已有订阅。
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, self.sessionID == id, self.isRunning else { return }
            if !self.isConfirmed {
                self.session?.triggerFastBurst(seconds: 15.0)
                self.keepAlive?.nudgeLocationSubscription()
                self.appendLog("lock_watchdog_nudge_3")
            }
            // 阶段 4（14s）：仍未被系统采纳，才拉起画中画引导并用 prefs:root 直达定位服务页。
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, self.sessionID == id, self.isRunning else { return }
            if !self.isConfirmed {
                self.needsLocationServiceRefresh = true
                if UIApplication.shared.applicationState == .active {
                    self.statusText = "需要刷新定位服务：正在打开定位服务设置；远距离改点请先开飞行模式并彻底关闭 Wi‑Fi"
                    self.appendLog("needs_location_service_refresh")
                    self.launchLocationRefreshGuide()
                } else {
                    self.statusText = "需要刷新定位服务：回到 App 后自动打开定位服务引导（远距离改点先开飞行模式并彻底关闭 Wi‑Fi）"
                    self.appendLog("needs_location_service_refresh_deferred")
                }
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
                lines.append("⚠️ 等待刷新定位服务：远距离改点先开飞行模式并彻底关闭 Wi‑Fi；设置 → 隐私与安全性 → 定位服务 关闭约 18–25 秒后再打开")
            } else {
                lines.append("⏳ 外设定位启动中，等待系统确认…")
            }
            if !lastFixSummary.isEmpty { lines.append("定位：\(lastFixSummary)") }
        } else {
            lines.append("ℹ️ 外设定位未启动，点「改到此处」自动启动")
            if let lastError { lines.append("上次错误：\(lastError)") }
            if !lastFixSummary.isEmpty { lines.append("上次定位：\(lastFixSummary)") }
        }
        if !logLines.isEmpty {
            lines.append("最近事件：\n" + logLines.suffix(30).joined(separator: "\n"))
        }
        lines.append("ℹ️ 不依赖 Shadowrocket / 配对文件，纯 5G、关闭 Wi‑Fi 可用")
        return lines.joined(separator: "\n")
    }

    private func appendLog(_ line: String) {
        let stamped = "[\(Self.logTimeFormatter.string(from: Date()))] \(line)"
        logLines.append(stamped)
        if logLines.count > 200 {
            logLines.removeFirst(logLines.count - 200)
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
