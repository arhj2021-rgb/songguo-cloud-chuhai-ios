import Foundation

private let songguoEMLogCallback: @convention(c) (Int32, UnsafePointer<CChar>?) -> Bool = { level, message in
    let text = message.map { String(cString: $0) } ?? ""
    NSLog("SONGGUO_EMP_IO lv=%d %@", level, text)
    return true
}

/// 在松果 App 进程内起一个本地 WireGuard 回环服务（127.0.0.1:51820）。
/// Shadowrocket 开启「包含路由 10.7.0.1/32」后会作为自带的 WireGuard EMP 客户端连到这里，
/// 把去往 10.7.0.1 的包交换源/目的 IP 后原样送回本机协议栈，从而抵达本机 remotepairingd。
/// 服务随 App 启动；App 被划掉后进程退出，重新打开 App 会自动再拉起。
final class EMProxyServer {
    static let shared = EMProxyServer()

    private let bindAddress = "127.0.0.1:51820"
    private(set) var lastReturnCode: Int32?
    private var running = false

    private init() {}

    var isRunning: Bool { running }

    func startIfNeeded() {
        guard !running else { return }
        set_log_callback(songguoEMLogCallback)
        let code = bindAddress.withCString { start_emotional_damage($0) }
        lastReturnCode = code
        running = (code == 0)
        NSLog("SONGGUO_EMP start %@ ret=%d running=%d", bindAddress, code, running ? 1 : 0)
    }

    func stop() {
        guard running else { return }
        let code = stop_emotional_damage()
        running = false
        NSLog("SONGGUO_EMP stop ret=%d", code)
    }
}
