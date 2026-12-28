import Combine
import Foundation
import UIKit

/// 手机 App 内一键续签：通过云端把请求发给 Windows 桌面桥；
/// 桌面桥在本机自动重签并通过同一 Wi-Fi 直装 iPhone（不再走会被免费证书拒绝的系统 OTA）。
final class RenewalInstaller: NSObject, ObservableObject {
    static let shared = RenewalInstaller()

    enum State: Equatable {
        case idle
        case requesting
        case waitingPC
        case success(String)
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var detail: String = ""

    private var task: Task<Void, Never>?

    var isBusy: Bool {
        state == .requesting || state == .waitingPC
    }

    var buttonTitle: String {
        switch state {
        case .idle: return "一键续签并安装"
        case .requesting: return "正在通知电脑端…"
        case .waitingPC: return "电脑端正在重签并安装…"
        case .success: return "已更新，重新打开 App"
        case .failed: return "重试一键续签"
        }
    }

    private override init() {
        super.init()
    }

    func install() {
        DispatchQueue.main.async { [weak self] in
            self?.begin()
        }
    }

    private func begin() {
        task?.cancel()
        setIdleTimerDisabled(true)
        state = .requesting
        detail = "正在通知电脑端的松果软件…"
        task = Task { [weak self] in
            await self?.run()
        }
    }

    private func setState(_ newState: State, detail text: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if Task.isCancelled { return }
            self.state = newState
            self.detail = text
        }
    }

    private func setIdleTimerDisabled(_ disabled: Bool) {
        if Thread.isMainThread {
            UIApplication.shared.isIdleTimerDisabled = disabled
        } else {
            DispatchQueue.main.async {
                UIApplication.shared.isIdleTimerDisabled = disabled
            }
        }
    }

    private func finishSuccess(_ message: String, build: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let text = message.isEmpty
                ? (build.isEmpty ? "新签名已安装到本机，重新打开 App 即可生效。" : "新签名 build \(build) 已安装到本机，重新打开 App 即可生效。")
                : message
            self.state = .success(text)
            self.detail = text
            setIdleTimerDisabled(false)
        }
    }

    private func finishFailure(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.state = .failed(message)
            self.detail = message
            setIdleTimerDisabled(false)
        }
    }

    private var baseURL: String {
        let raw = APIClient.shared.cloudBase.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = raw.isEmpty ? APIClient.shared.defaultBase : raw
        return base.hasSuffix("/") ? String(base.dropLast()) : base
    }

    private func run() async {
        do {
            let requestID = try await sendRenewRequest()
            guard !Task.isCancelled else { return }
            await waitForBridge(requestID: requestID)
        } catch is CancellationError {
            return
        } catch {
            setIdleTimerDisabled(false)
            finishFailure("通知电脑端失败：\(error.localizedDescription)")
        }
    }

    private struct CloudError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private func sendRenewRequest() async throws -> String {
        guard let url = URL(string: baseURL + "/ota/renew-request") else {
            throw CloudError(message: "云端地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let udid = (UIDevice.current.identifierForVendor?.uuidString ?? "")
        let body: [String: Any] = ["source": "ios-app", "udid": udid]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw CloudError(message: "云端返回异常")
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rid = obj["request_id"] as? String, !rid.isEmpty else {
            throw CloudError(message: "云端没有返回续签编号")
        }
        setIdleTimerDisabled(true)
        setState(.waitingPC, detail: "已通知电脑端松果软件：正在同一 Wi-Fi 下重签并安装到本机…请保持本机与电脑连接同一个 Wi-Fi，期间 App 可能被系统自动替换，稍后重新打开即可。")
        return rid
    }

    private func waitForBridge(requestID: String) async {
        let started = Date()
        var sawRunning = false
        var lastMessage = ""

        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if Task.isCancelled { return }
            if Date().timeIntervalSince(started) > 160 {
                setIdleTimerDisabled(false)
                finishFailure("等待电脑端超时：请确认电脑端松果软件已打开，且手机与电脑在同一 Wi-Fi 后重试。")
                return
            }

            guard let payload = await fetchStatus(requestID: requestID) else { continue }
            let stateStr = (payload["state"] as? String) ?? ""
            let message = (payload["message"] as? String) ?? ""
            let build = (payload["build"] as? String) ?? ""

            switch stateStr {
            case "success":
                finishSuccess(message, build: build)
                return
            case "error":
                setIdleTimerDisabled(false)
                finishFailure(message.isEmpty ? "电脑端续签失败，请查看电脑端松果软件日志。" : message)
                return
            case "running":
                sawRunning = true
                if !message.isEmpty, message != lastMessage {
                    lastMessage = message
                    setState(.waitingPC, detail: message + "\n请保持本机与电脑连接同一个 Wi-Fi，不要锁屏。")
                }
            case "queued":
                if !sawRunning && Date().timeIntervalSince(started) > 14 {
                    setIdleTimerDisabled(false)
                    finishFailure("电脑端没有响应：请确认已打开 Windows 版「松果网络 iOS 自签版」软件，并让手机和电脑连接同一个 Wi-Fi。")
                    return
                }
            default:
                if !sawRunning && Date().timeIntervalSince(started) > 14 {
                    setIdleTimerDisabled(false)
                    finishFailure("电脑端没有响应：请确认已打开 Windows 版「松果网络 iOS 自签版」软件，并让手机和电脑连接同一个 Wi-Fi。")
                    return
                }
            }
        }
    }

    private func fetchStatus(requestID: String) async -> [String: Any]? {
        guard var comps = URLComponents(string: baseURL + "/ota/renew-status") else { return nil }
        comps.queryItems = [URLQueryItem(name: "request_id", value: requestID)]
        guard let url = comps.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            if let matched = obj["matched"] as? Bool, !matched { return nil }
            return obj["status"] as? [String: Any]
        } catch {
            return nil
        }
    }
}