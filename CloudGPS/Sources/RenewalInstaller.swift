import Combine
import Darwin
import Foundation
import Network
import Security
import UIKit

/// 本机 OTA 安装服务：App 自己下载云端已重签的 IPA 到沙盒，再通过本机 Wi-Fi 地址
/// 提供给系统 itunesstored 安装。描述文件必须由外部 HTTPS 主机下发（iOS 拒绝本机地址的
/// manifest URL），清单里的 IPA 地址可以指回本机。
final class LocalIPAServer {
    static let shared = LocalIPAServer()

    private let queue = DispatchQueue(label: "com.songguo.cloudgps.localipa")
    private var listener: NWListener?
    private(set) var port: UInt16 = 18080
    private(set) var localIPAddress: String = ""
    private(set) var token: String = ""
    private var ipaURL: URL?
    private var ready = false
    private(set) var lastRequest: String = ""

    private init() {}

    func start(ipaURL: URL, preferredPort: UInt16 = 18080) throws -> UInt16 {
        self.ipaURL = ipaURL
        if let ip = Self.currentPrivateIPv4() {
            localIPAddress = ip
        }
        if token.isEmpty {
            token = Self.randomToken()
        }
        if ready { return port }
        if listener != nil {
            // 已经在启动或运行中，沿用当前端口
            return port
        }
        var lastError: Error?
        for candidate in UInt16(preferredPort)...UInt16(preferredPort &+ 8) {
            guard let nwPort = NWEndpoint.Port(rawValue: candidate) else { continue }
            do {
                let l = try NWListener(using: .tcp, on: nwPort)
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

    var ipaURLString: String? {
        guard !localIPAddress.isEmpty, !token.isEmpty else { return nil }
        return "http://\(localIPAddress):\(port)/\(token)/app.ipa"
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
        if !token.isEmpty, path == "/\(token)/app.ipa" {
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

        send(status: "404 Not Found", type: "text/plain", body: Data("not found".utf8), method: method, connection: connection)
    }

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// 当前可用的私有 IPv4 地址：优先 Wi‑Fi (en0)，其次热点桥接/蜂窝。
    private static func currentPrivateIPv4() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var candidates: [(name: String, ip: String)] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let addr = entry.ifa_addr else { continue }
            guard Int32(addr.pointee.sa_family) == AF_INET else { continue }
            let flags = Int32(entry.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            guard result == 0 else { continue }
            let ip = String(cString: host)
            guard isPrivateIPv4(ip) else { continue }
            candidates.append((String(cString: entry.ifa_name), ip))
        }
        func rank(_ name: String) -> Int {
            if name == "en0" { return 0 }
            if name.hasPrefix("bridge") || name.hasPrefix("en") { return 1 }
            return 2
        }
        return candidates.sorted { rank($0.name) < rank($1.name) }.first?.ip
    }

    private static func isPrivateIPv4(_ ip: String) -> Bool {
        var addr = in_addr()
        guard inet_pton(AF_INET, ip, &addr) == 1 else { return false }
        let value = UInt32(bigEndian: addr.s_addr)
        let first = (value >> 24) & 0xFF
        let second = (value >> 16) & 0xFF
        if first == 10 { return true }
        if first == 192 && second == 168 { return true }
        if first == 172 && (16...31).contains(second) { return true }
        if first == 100 && (64...127).contains(second) { return true }
        return false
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
/// 采用 256KB 分片并行 + 单分片自动重试，规避移动网络长连接被中途断开的问题。
final class RenewalInstaller: NSObject, ObservableObject {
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

    private struct Chunk {
        let index: Int
        let start: Int64
        let end: Int64
        var expectedLength: Int { Int(end - start + 1) }
    }

    private enum DownloadError: LocalizedError {
        case badResponse
        case http(Int)
        case missingSize
        case unsupportedRange
        case chunkFailed

        var errorDescription: String? {
            switch self {
            case .badResponse: return "服务器返回异常。"
            case .http(let code): return "云端返回 HTTP \(code)。"
            case .missingSize: return "云端没有返回安装包大小。"
            case .unsupportedRange: return "云端不支持分段下载。"
            case .chunkFailed: return "多个分片重试后仍失败，请检查网络后重试。"
            }
        }
    }

    private let lock = NSLock()
    private var generation = 0
    private var running = false
    private let chunkSize: Int64 = 256 * 1024
    private let maxParallel = 1
    private let maxAttempts = 3
    private let chunkTimeout: TimeInterval = 15

    private override init() {
        super.init()
    }

    /// 主线路走 songguo.qd.je（Netlify 代理），失败时自动切 VPS 直连备用线路。
    static var downloadURLs: [URL] {
        var list: [URL] = []
        if let primary = URL(string: "https://songguo.qd.je/cloud-gps/ota/SongguoCloudGPS-latest-signed.ipa") {
            list.append(primary)
        }
        if let backup = URL(string: "http://107.149.103.58/cloud-gps/ota/SongguoCloudGPS-latest-signed.ipa") {
            list.append(backup)
        }
        return list
    }

    static var downloadURL: URL? {
        downloadURLs.first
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
        // 如果已经下载完成且停在“再次唤起本机安装”，直接重新打开系统安装确认。
        if state == .installing, !running, let cached = cachedIPAURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: cached.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value, size > 500_000 {
            DispatchQueue.main.async {
                do {
                    _ = try LocalIPAServer.shared.start(ipaURL: cached)
                    self.detail = "正在唤起系统安装确认：请点「安装」。"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                        self?.openSystemInstall()
                    }
                } catch {
                    self.state = .failed("本机安装服务启动失败：\(error.localizedDescription)")
                    self.detail = "本机安装服务启动失败：\(error.localizedDescription)"
                }
            }
            return
        }

        let gen: Int = {
            lock.lock()
            defer { lock.unlock() }
            guard !running else { return -1 }
            running = true
            generation += 1
            return generation
        }()
        guard gen > 0 else { return }

        DispatchQueue.main.async {
            self.state = .downloading
            self.progress = 0
            self.detail = "正在连接云端获取已重签安装包…"
            UIApplication.shared.isIdleTimerDisabled = true
        }
        let urls = Self.downloadURLs
        guard !urls.isEmpty else {
            finishFailure("下载地址无效", gen: gen)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            await self.runDownload(urls: urls, gen: gen)
        }
    }

    // MARK: - 分段下载

    private func runDownload(urls: [URL], gen: Int) async {
        var lastError: Error = DownloadError.chunkFailed
        for (index, url) in urls.enumerated() {
            if Task.isCancelled { return }
            let isBackup = index > 0
            if isBackup {
                update(gen: gen, progress: 0, detail: "主线路不稳定，正在切换备用直连线路下载…")
            }
            do {
                try await download(from: url, gen: gen)
                return
            } catch {
                lastError = error
            }
        }
        finishFailure("下载失败：\(downloadErrorText(lastError))", gen: gen)
    }

    private func download(from url: URL, gen: Int) async throws {
            let probe = try await probe(url: url)
            if let whole = probe.wholeFile {
                try await finish(ipaData: whole, gen: gen)
                return
            }
            let total = probe.totalBytes
            guard total > 500_000 else {
                finishFailure("安装包异常（\(total) 字节），请检查云端文件。", gen: gen)
                return
            }
            update(gen: gen, progress: 0, detail: "正在分段下载已重签安装包 0%（0.0/\(megabytes(total)) MB）")

            var chunks: [Chunk] = []
            var offset: Int64 = 0
            var index = 0
            while offset < total {
                let end = min(total - 1, offset + chunkSize - 1)
                chunks.append(Chunk(index: index, start: offset, end: end))
                offset = end + 1
                index += 1
            }

            var buffer = Data(count: Int(total))
            var completedBytes: Int64 = 0
            var failed = false
            var nextIndex = 0

            try await withThrowingTaskGroup(of: (Chunk, Data?).self) { group in
                for _ in 0..<min(maxParallel, chunks.count) {
                    let chunk = chunks[nextIndex]
                    nextIndex += 1
                    group.addTask { [weak self] in
                        guard let self else { return (chunk, nil) }
                        let data = await self.fetchChunkWithRetry(url: url, chunk: chunk, gen: gen)
                        return (chunk, data)
                    }
                }
                while let (chunk, dataOpt) = try await group.next() {
                    if let data = dataOpt, data.count == chunk.expectedLength {
                        let start = Int(chunk.start)
                        buffer.replaceSubrange(start..<(start + data.count), with: data)
                        completedBytes += Int64(data.count)
                        let p = Double(completedBytes) / Double(total)
                        update(gen: gen, progress: p, detail: String(format: "正在分段下载已重签安装包 %.0f%%（%.1f/%@ MB）", p * 100, Double(completedBytes) / 1_048_576.0, megabytes(total)))
                    } else {
                        failed = true
                        group.cancelAll()
                    }
                    if !failed, nextIndex < chunks.count {
                        let nextChunk = chunks[nextIndex]
                        nextIndex += 1
                        group.addTask { [weak self] in
                            guard let self else { return (nextChunk, nil) }
                            let data = await self.fetchChunkWithRetry(url: url, chunk: nextChunk, gen: gen)
                            return (nextChunk, data)
                        }
                    }
                }
            }
            if failed { throw DownloadError.chunkFailed }
            try await finish(ipaData: buffer, gen: gen)
    }

    private func probe(url: URL) async throws -> (totalBytes: Int64, wholeFile: Data?) {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = chunkTimeout
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw DownloadError.badResponse }
        if http.statusCode == 206 {
            guard let range = http.value(forHTTPHeaderField: "Content-Range"),
                  let totalPart = range.components(separatedBy: "/").last?.trimmingCharacters(in: .whitespaces),
                  let total = Int64(totalPart) else {
                throw DownloadError.missingSize
            }
            return (total, nil)
        }
        if http.statusCode == 200 {
            // 服务端不支持 Range 时，首个请求就是完整安装包。
            return (Int64(data.count), data)
        }
        throw DownloadError.http(http.statusCode)
    }

    private func fetchChunkWithRetry(url: URL, chunk: Chunk, gen: Int) async -> Data? {
        for attempt in 1...maxAttempts {
            if Task.isCancelled { return nil }
            do {
                let data = try await fetchChunk(url: url, start: chunk.start, end: chunk.end)
                if data.count == chunk.expectedLength { return data }
            } catch {
                if Task.isCancelled { return nil }
            }
            if attempt < maxAttempts {
                let delay = min(0.5 * Double(attempt), 3.0)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
        return nil
    }

    private func fetchChunk(url: URL, start: Int64, end: Int64) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = chunkTimeout
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw DownloadError.badResponse }
        guard http.statusCode == 206 || http.statusCode == 200 else { throw DownloadError.http(http.statusCode) }
        return data
    }

    // MARK: - 保存并唤起系统安装

    private func finish(ipaData: Data, gen: Int) async throws {
        guard ipaData.count > 500_000 else {
            finishFailure("安装包异常（\(ipaData.count) 字节），请检查云端文件。", gen: gen)
            return
        }
        guard let cached = cachedIPAURL else {
            finishFailure("无法创建本机缓存目录。", gen: gen)
            return
        }
        do {
            try ipaData.write(to: cached, options: .atomic)
        } catch {
            finishFailure("保存安装包失败：\(error.localizedDescription)", gen: gen)
            return
        }
        let size = Int64(ipaData.count)
        DispatchQueue.main.async {
            self.lock.lock()
            let ok = self.generation == gen
            if ok { self.running = false }
            self.lock.unlock()
            guard ok else { return }
            self.state = .installing
            self.progress = 1
            self.detail = "已下载 \(String(format: "%.1f", Double(size) / 1_048_576.0)) MB，正在启动本机安装服务…"
            do {
                _ = try LocalIPAServer.shared.start(ipaURL: cached)
                guard LocalIPAServer.shared.ipaURLString != nil else {
                    self.state = .failed("没有检测到本机 Wi‑Fi 地址：请先连接 Wi‑Fi 后再试。")
                    self.detail = "没有检测到本机 Wi‑Fi 地址：请先连接 Wi‑Fi 后再试。"
                    UIApplication.shared.isIdleTimerDisabled = false
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    self?.detail = "正在通过云端描述文件唤起系统安装确认：请点「安装」。"
                    self?.openSystemInstall()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 180) {
                    UIApplication.shared.isIdleTimerDisabled = false
                }
            } catch {
                self.state = .failed("本机安装服务启动失败：\(error.localizedDescription)")
                self.detail = "本机安装服务启动失败：\(error.localizedDescription)"
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
    }

    private func openSystemInstall() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.openSystemInstall() }
            return
        }
        guard let ipaString = LocalIPAServer.shared.ipaURLString else {
            detail = "没有检测到本机 Wi‑Fi 地址：请先连接 Wi‑Fi 后再试。"
            return
        }
        let bundleID = Bundle.main.bundleIdentifier ?? "com.songguo.cloudgps"
        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
        let title = "松果网络 iOS 自签版"
        let manifest = "https://songguo.qd.je/cloud-gps/ota/manifest.php"
            + "?bundle=\(urlEncode(bundleID))"
            + "&version=\(urlEncode(version))"
            + "&title=\(urlEncode(title))"
            + "&url=\(urlEncode(ipaString))"
        let link = "itms-services://?action=download-manifest&url=\(urlEncode(manifest))"
        guard let url = URL(string: link) else {
            detail = "无法生成本机安装链接。"
            return
        }
        UIApplication.shared.open(url, options: [:]) { [weak self] ok in
            DispatchQueue.main.async {
                if ok {
                    self?.detail = "已唤起系统安装确认：请点「安装」，保持本 App 在前台直到安装完成。"
                } else {
                    self?.detail = "系统没有接管本机安装链接，请稍后重试。"
                }
            }
        }
    }

    private func urlEncode(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    // MARK: - 状态与文案

    private func update(gen: Int, progress: Double? = nil, detail: String? = nil) {
        DispatchQueue.main.async {
            self.lock.lock()
            let ok = self.generation == gen
            self.lock.unlock()
            guard ok else { return }
            if let progress { self.progress = progress }
            if let detail { self.detail = detail }
        }
    }

    private func finishFailure(_ message: String, gen: Int) {
        DispatchQueue.main.async {
            self.lock.lock()
            let ok = self.generation == gen
            if ok { self.running = false }
            self.lock.unlock()
            guard ok else { return }
            self.state = .failed(message)
            self.detail = message
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func megabytes(_ bytes: Int64) -> String {
        String(format: "%.1f", Double(bytes) / 1_048_576.0)
    }

    private func downloadErrorText(_ error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet: return "网络未连接。"
            case .timedOut: return "请求超时。"
            case .networkConnectionLost: return "网络连接已中断。"
            default: return urlError.localizedDescription
            }
        }
        return error.localizedDescription
    }
}