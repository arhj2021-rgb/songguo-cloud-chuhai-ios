import Foundation
import UIKit

/// 通过 Apple 快捷指令（Shortcuts）打开个人热点。
/// iOS 27 第三方自签 App 调 Netrb 的 NETRBClientCreate 返回空；用户创建的
/// 「SongguoHotspot」快捷指令拥有系统设置权限，可由 URL Scheme 唤起并 x-success 回调。
enum HotspotShortcut {
    static let shortcutName = "SongguoHotspot"
    private static let lock = NSLock()
    private static var waiters: [DispatchSemaphore] = []
    private static var pending = false

    static var runURL: URL {
        var comps = URLComponents()
        comps.scheme = "shortcuts"
        comps.host = "x-callback-url"
        comps.path = "/run-shortcut"
        comps.queryItems = [
            URLQueryItem(name: "name", value: shortcutName),
            URLQueryItem(name: "x-success", value: "songguo://hotspot-done")
        ]
        return comps.url!
    }

    /// 同步唤起快捷指令并等待 x-success 回调；只能在后台线程调用。
    static func enableSync(timeout: TimeInterval = 20) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        lock.lock()
        waiters.append(sem)
        let shouldOpen = !pending
        pending = true
        lock.unlock()
        if shouldOpen {
            DispatchQueue.main.async {
                NSLog("SONGGUO_HOTSPOT_SHORTCUT open url=%@", runURL.absoluteString)
                UIApplication.shared.open(runURL, options: [:]) { ok in
                    NSLog("SONGGUO_HOTSPOT_SHORTCUT open completed ok=%d", ok ? 1 : 0)
                    if !ok {
                        lock.lock()
                        pending = false
                        let list = waiters
                        waiters = []
                        lock.unlock()
                        list.forEach { $0.signal() }
                    }
                }
            }
        }
        let result = sem.wait(timeout: .now() + timeout)
        lock.lock()
        pending = false
        lock.unlock()
        return result == .success
    }

    static func handleCallback(_ url: URL) {
        NSLog("SONGGUO_HOTSPOT_SHORTCUT callback url=%@", url.absoluteString)
        lock.lock()
        let list = waiters
        waiters = []
        pending = false
        lock.unlock()
        list.forEach { $0.signal() }
    }
}
