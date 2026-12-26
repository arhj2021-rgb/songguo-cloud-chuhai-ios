import Foundation
import Libbox
import NetworkExtension
import UIKit
import os

enum Variant {
    static let underAppStore = false
    static let useSystemExtension = false
    static let inDebug = false
}

extension Logger {
    init(category: String) {
        self.init(subsystem: "com.songguo.cloudgps.tunnel", category: category)
    }
}

/// 松果内置 VPN 隧道：承载自签版 sing-box，负责 5G 下访问 10.7.0.1 回环与本机代理分流。
class ExtensionProvider: NEPacketTunnelProvider {
    struct OverridePreferences {
        var includeAllNetworks: Bool = false
        var systemProxyEnabled: Bool = true
        var excludeDefaultRoute: Bool = false
        var autoRouteUseSubRangesByDefault: Bool = false
        var excludeAPNsRoute: Bool = false
    }

    private let stateLock = NSLock()
    private var storedCommandServer: LibboxCommandServer?
    var commandServer: LibboxCommandServer? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return storedCommandServer
        }
        set {
            stateLock.lock()
            defer { stateLock.unlock() }
            storedCommandServer = newValue
        }
    }

    private var platformInterface: ExtensionPlatformInterface?
    var tunnelOptions: [String: NSObject]?
    var overridePreferences: OverridePreferences?

    private let serviceQueue = DispatchQueue(label: "com.songguo.cloudgps.tunnel.service")
    private var serviceStopped = false

    func writeMessage(_ message: String) {
        guard let commandServer else { return }
        commandServer.writeMessage(0, message: message)
    }

    private func makeDirectory(_ url: URL) throws -> String {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func startService() throws {
        guard let commandServer else {
            throw NSError(domain: "SongguoTunnel", code: 1, userInfo: [NSLocalizedDescriptionKey: "command server stopped"])
        }
        guard let configContent = tunnelOptions?["configContent"] as? String else {
            throw NSError(domain: "SongguoTunnel", code: 2, userInfo: [NSLocalizedDescriptionKey: "missing configContent"])
        }
        let options = LibboxOverrideOptions()
        do {
            try commandServer.startOrReloadService(configContent, options: options)
        } catch {
            throw NSError(domain: "SongguoTunnel", code: 3, userInfo: [NSLocalizedDescriptionKey: "start service: \(error.localizedDescription)"])
        }
    }

    override func startTunnel(options startOptions: [String: NSObject]?) async throws {
        var effectiveOptions: [String: NSObject] = [:]
        if let startOptions {
            effectiveOptions = startOptions
        }
        if effectiveOptions["configContent"] as? String == nil {
            let providerConfig = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
            if let stored = providerConfig?["configContent"] as? String {
                effectiveOptions["configContent"] = stored as NSString
            }
        }
        guard let configContent = effectiveOptions["configContent"] as? String else {
            throw NSError(domain: "SongguoTunnel", code: 2, userInfo: [NSLocalizedDescriptionKey: "missing configContent"])
        }
        effectiveOptions["configContent"] = NSString(string: configContent)
        tunnelOptions = effectiveOptions
        overridePreferences = OverridePreferences()
        serviceStopped = false

        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let baseDir = support.appendingPathComponent("songguo-singbox", isDirectory: true)
        let basePath = try makeDirectory(baseDir)
        let workingPath = try makeDirectory(baseDir.appendingPathComponent("working", isDirectory: true))
        let tempPath = NSTemporaryDirectory()

        let setupOptions = LibboxSetupOptions()
        setupOptions.basePath = basePath
        setupOptions.workingPath = workingPath
        setupOptions.tempPath = tempPath
        setupOptions.logMaxLines = 3000
        setupOptions.debug = false
        setupOptions.appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        setupOptions.appMarketingVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.2.16"

        var setupError: NSError?
        LibboxSetup(setupOptions, &setupError)
        if let setupError {
            throw NSError(domain: "SongguoTunnel", code: 4, userInfo: [NSLocalizedDescriptionKey: "setup service: \(setupError.localizedDescription)"])
        }

        let platformInterface = ExtensionPlatformInterface(self)
        self.platformInterface = platformInterface

        var error: NSError?
        let server = LibboxNewCommandServer(platformInterface, platformInterface, &error)
        if let error {
            throw NSError(domain: "SongguoTunnel", code: 5, userInfo: [NSLocalizedDescriptionKey: "create command server: \(error.localizedDescription)"])
        }
        commandServer = server
        do {
            try server!.start()
        } catch {
            throw NSError(domain: "SongguoTunnel", code: 6, userInfo: [NSLocalizedDescriptionKey: "start command server: \(error.localizedDescription)"])
        }
        try startService()
        writeMessage("(songguo-tunnel) started")
    }

    func stopService() {
        do {
            try commandServer?.closeService()
        } catch {
            writeMessage("(songguo-tunnel) stop service: \(error.localizedDescription)")
        }
        platformInterface?.reset()
    }

    func reloadService() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            serviceQueue.async { [self] in
                do {
                    if serviceStopped {
                        throw NSError(domain: "SongguoTunnel", code: 7, userInfo: [NSLocalizedDescriptionKey: "service stopped"])
                    }
                    reasserting = true
                    defer { reasserting = false }
                    try startService()
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason) async {
        writeMessage("(songguo-tunnel) stopping, reason: \(reason)")
        serviceStopped = true
        stopService()
        let server = commandServer
        commandServer = nil
        tunnelOptions = nil
        if let server {
            try? await Task.sleep(nanoseconds: 100 * NSEC_PER_MSEC)
            server.close()
        }
        platformInterface = nil
    }

    override func sleep() async {
        commandServer?.pause()
    }

    override func wake() {
        commandServer?.wake()
    }
}

final class PacketTunnelProvider: ExtensionProvider {}