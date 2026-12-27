import Combine
import Foundation
import Network
import UIKit

/// 本机 OTA 安装服务：App 自己下载云端已重签的 IPA 到沙盒，再通过 127.0.0.1 提供
/// manifest.plist / app.ipa 供系统 itunesstored 安装，避免依赖电脑和第三方签名工具。
final class LocalIPAServer {
    static let shared = LocalIPAServer()

    private let queue = DispatchQueue(label: "com.songguo.cloudgps.localipa")
    private var listener: NWListener?
    private var port: UInt16 = 18080
    private var ipaURL: URL?
    private var ready = false
    private(set) var lastRequest: String = ""

    private init() {}

    func start(ipaURL: URL, preferredPort: UInt16 = 18080) throws -> UInt16 {
        self.ipaURL = ipaURL
        if ready { return port }
        if let existing = listener {
            // 已经在启动或运行中，等它就绪
            _ = existing
            return port
        }
        var lastError: Error?
        for candidate in UInt16(preferredPort)...UInt16(preferredPort &+ 8) {
            guard let nwPort = NWEndpoint.Port(rawValue: candidate) else { continue }
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: nwPort)
            do {
                let l = try NWListener(using: params)
                l.newConnectionHandler = { [weak self] connection in
                    self?.handle(connection)
                }
                l.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.port = candidate
                        self.ready = true
                    case .failed(let error):
                        self.lastRequest = "listener failed: \(error.localizedDescription)"
                        self.ready = false
                        self.listener = nil
                    default:
                        break
                    }
                }
                l.start(queue: queue)
                listener = l
                port = candidate
                return candidate
            } catch {
                lastError = error
            }
        }
        throw lastError ?? NSError(domain: "LocalIPAServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法启动本机安装服务"])
    }

    func stop() {
        listener?.cancel()
        listener = nil
        ready = false
        ipaURL = nil
    }

    var manifestURL: URL? {
        URL(string: "http://127.0.0.1:\(port)/manifest.plist")
    }

    var installURL: URL? {
        guard let manifestURL,
              let encoded = manifestURL.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
            return nil
        }
        return URL(string: "itms-services://?action=download-manifest&url=\(encoded)")
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, error in
            guard let self else { connection.cancel(); return }
            if error != nil {
                connection.cancel()
                return
            }
            guard let data, let request = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let lines = request.components(separatedBy: "\r\n")
            let firstLine = lines.first ?? ""
            let parts = firstLine.split(separator: " ")
            let method = parts.count >= 1 ? String(parts[0]) : "GET"
            let path = parts.count >= 2 ? String(parts[1]).components(separatedBy: "?")[0] : "/"
            let rangeHeader = lines.first(where: { $0.lowercased().hasPrefix("range:") })
                .map { $0.components(separatedBy: ":").dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces) }
            self.lastRequest = "\(Date()) \(method) \(path)"
            self.respond(method: method, path: path, rangeHeader: rangeHeader, connection: connection)
        }
    }

    private func respond(method: String, path: String, rangeHeader: String?, connection: NWConnection) {
        if path == "/app.ipa" {
            guard let ipaURL, let data = try? Data(contentsOf: ipaURL), !data.isEmpty else {
                send(status: "404 Not Found", type: "text/plain", body: Data("ipa missing".utf8), method: method, connection: connection)
                return
            }
            if let rangeHeader, rangeHeader.lowercased().hasPrefix("bytes=") {
                let spec = String(rangeHeader.dropFirst("bytes=".count)).components(separatedBy: ",").first ?? ""
                let bounds = spec.components(separatedBy: "-")
                if bounds.count == 2, let start = Int(bounds[0].trimmingCharacters(in: .whitespaces)) {
                    let end = bounds[1].isEmpty ? data.count - 1 : min(data.count - 1, Int(bounds[1]) ?? data.count - 1)
                    if start >= 0, start <= end, start < data.count {
                        let slice = data.subdata(in: start..<(end + 1))
                        let headers = "HTTP/1.1 206 Partial Content\r\nContent-Type: application/octet-stream\r\nContent-Length: \(slice.count)\r\nContent-Range: bytes \(start)-\(end)/\(data.count)\r\nAccept-Ranges: bytes\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                        sendRaw(headers: headers, body: method == "HEAD" ? Data() : slice, connection: connection)
                        return
                    }
                }
            }
            let headers = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(data.count)\r\nAccept-Ranges: bytes\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            sendRaw(headers: headers, body: method == "HEAD" ? Data() : data, connection: connection)
            return
        }

        if path == "/manifest.plist" {
            let bundleID = Bundle.main.bundleIdentifier ?? "com.songguo.cloudgps"
            let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
            let title = "松果网络 iOS 自签版"
            let ipa = "http://127.0.0.1:\(port)/app.ipa"
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
              <key>items</key>
              <array>
                <dict>
                  <key>assets</key>
                  <array>
                    <dict>
                      <key>kind</key>
                      <string>software-package</string>
                      <key>url</key>
                      <string>\(ipa)</string>
                    </dict>
                  </array>
                  <key>metadata</key>
                  <dict>
                    <key>bundle-identifier</key>
                    <string>\(bundleID)</string>
                    <key>bundle-version</key>
                    <string>\(version)</string>
                    <key>kind</key>
                    <string>software</string>
                    <key>title</key>
                    <string>\(title)</string>
                  </dict>
                </dict>
              </array>
            </dict>
            </plist>
            """
            send(status: "200 OK", type: "application/xml", body: Data(xml.utf8), method: method, connection: connection)
            return
        }

        if path == "/install" || path == "/" {
            let html = """
            <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
            <title>松果网络本机安装</title></head><body style="font-family:-apple-system;padding:24px">
            <h2>松果网络本机安装</h2>
            <p>正在唤起系统安装确认，请点「安装」。</p>
            <p><a href="itms-services://?action=download-manifest&url=http%3A%2F%2F127.0.0.1%3A\(port)%2Fmanifest.plist">点这里重新唤起安装</a></p>
            <script>location.href='itms-services://?action=download-manifest&url=http%3A%2F%2F127.0.0.1%3A\(port)%2Fmanifest.plist';</script>
            </body></html>
            """
            send(status: "200 OK", type: "text/html; charset=utf-8", body: Data(html.utf8), method: method, connection: connection)
            return
        }

        send(status: "404 Not Found", type: "text/plain", body: Data("not found".utf8), method: method, connection: connection)
    }

    private func send(status: String, type: String, body: Data, method: String, connection: NWConnection) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        sendRaw(headers: header, body: method == "HEAD" ? Data() : body, connection: connection)
    }

    private func sendRaw(headers: String, body: Data, connection: NWConnection) {
        var payload = Data(headers.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

/// 下载云端已重签 IPA 并触发本机安装。
final class RenewalInstaller: NSObject, ObservableObject, URLSessionDownloadDelegate {
    static let shared = RenewalInstaller()

    enum State: Equatable {
        case idle
        case downloading
        case installing
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var progress: Double = 0
    @Published private(set) var detail: String = ""

    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var pendingDestination: URL?

    private override init() {
        super.init()
    }

    static var downloadURL: URL? {
        URL(string: "https://songguo.qd.je/cloud-gps/ota/SongguoCloudGPS-latest-signed.ipa")
    }

    private var cachedIPAURL: URL? {
        guard let dir = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else {
            return nil
        }
        let folder = dir.appendingPathComponent("Renewal", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("renewal.ipa")
    }

    func install() {
        guard state != .downloading else { return }
        DispatchQueue.main.async {
            self.state = .downloading
            self.progress = 0
            self.detail = "正在连接云端获取已重签安装包…"
        }
        guard let url = Self.downloadURL else {
            fail("下载地址无效")
            return
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 60
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 600
        let s = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        session = s
        let t = s.downloadTask(with: request)
        task = t
        t.resume()
    }

    private func fail(_ message: String) {
        DispatchQueue.main.async {
            self.state = .failed(message)
            self.detail = message
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let p: Double = totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : 0
        DispatchQueue.main.async {
            self.progress = p
            if totalBytesExpectedToWrite > 0 {
                self.detail = String(format: "正在下载已重签安装包 %.0f%%（%.1f/%.1f MB）", p * 100, Double(totalBytesWritten) / 1_048_576.0, Double(totalBytesExpectedToWrite) / 1_048_576.0)
            } else {
                self.detail = String(format: "正在下载已重签安装包 %.1f MB", Double(totalBytesWritten) / 1_048_576.0)
            }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            fail("云端返回 HTTP \(http.statusCode)，可能还没有上传新的已签名安装包。")
            return
        }
        guard let cached = cachedIPAURL else {
            fail("无法创建本机缓存目录。")
            return
        }
        do {
            if FileManager.default.fileExists(atPath: cached.path) {
                try FileManager.default.removeItem(at: cached)
            }
            try FileManager.default.copyItem(at: location, to: cached)
        } catch {
            fail("保存安装包失败：\(error.localizedDescription)")
            return
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: cached.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 500_000 else {
            fail("安装包异常（\(size) 字节），请检查云端文件。")
            return
        }
        DispatchQueue.main.async {
            self.state = .installing
            self.progress = 1
            self.detail = "已下载 \(String(format: "%.1f", Double(size) / 1_048_576.0)) MB，正在启动本机安装服务…"
            do {
                let port = try LocalIPAServer.shared.start(ipaURL: cached)
                _ = port
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self.openSystemInstall()
                }
            } catch {
                self.state = .failed("本机安装服务启动失败：\(error.localizedDescription)")
                self.detail = "本机安装服务启动失败：\(error.localizedDescription)"
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            fail("下载失败：\(error.localizedDescription)")
        }
    }

    private func openSystemInstall() {
        if let url = LocalIPAServer.shared.installURL, UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url, options: [:]) { [weak self] ok in
                DispatchQueue.main.async {
                    if ok {
                        self?.detail = "已唤起系统安装确认：请点「安装」，保持本 App 在前台直到安装完成。"
                    } else {
                        self?.detail = "系统没有接管本机安装链接，请点「网页直装（备用）」。"
                    }
                }
            }
        } else if let manifest = LocalIPAServer.shared.manifestURL,
                  let encoded = manifest.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
                  let url = URL(string: "itms-services://?action=download-manifest&url=\(encoded)") {
            UIApplication.shared.open(url)
        } else {
            detail = "无法生成本机安装链接。"
        }
    }
}