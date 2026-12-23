import Foundation
import Libbox
import NetworkExtension
import os.log

private let singboxRouteLog = OSLog(
  subsystem: Bundle.main.bundleIdentifier ?? "NitroSingbox.PacketTunnel",
  category: "SingboxRoute"
)

final class PacketTunnelProvider: NEPacketTunnelProvider {
  private lazy var platformInterface = PacketTunnelPlatformInterface(provider: self)
  private var commandServer: LibboxCommandServer?
  private var commandClient: LibboxCommandClient?
  private var commandClientHandler: PacketTunnelStatusHandler?
  private var tailscaleStatusSubscription: LibboxTailscaleStatusSubscription?
  private var tailscaleStatusHandler: PacketTunnelTailscaleStatusHandler?
  private var tunnelOptions: [String: NSObject]?
  private var startOptionsURL: URL?
  private let traffic = PacketTunnelTrafficState()
  private let tailscale = PacketTunnelTailscaleState()

  var systemProxyEnabled: Bool {
    return (tunnelOptions?["systemProxyEnabled"] as? NSNumber)?.boolValue ?? false
  }

  var includeAllNetworks: Bool {
    return (tunnelOptions?["includeAllNetworks"] as? NSNumber)?.boolValue ?? false
  }

  override init() {
    LibboxPrepareCrashSignalHandlers()
    LibboxReinstallCrashSignalHandlers()
    super.init()
  }

  override func startTunnel(options startOptions: [String: NSObject]?) async throws {
    let directories = try prepareDirectories()
    startOptionsURL = directories.base.appendingPathComponent(
      ExtensionStartOptions.snapshotFileName
    )

    let effectiveOptions = try resolveStartOptions(startOptions)
    try applyAndPersistStartOptions(effectiveOptions)
    try setupLibbox(directories: directories)

    var serverError: NSError?
    guard
      let server = LibboxNewCommandServer(
        platformInterface,
        platformInterface,
        &serverError
      )
    else {
      throw serverError ?? PacketTunnelError.commandServerUnavailable
    }

    commandServer = server
    try server.start()
    try startOrReloadService()
    try startStatusClient()
    try startTailscaleStatusSubscription()
    server.writeMessage(2, message: "(packet-tunnel): started")
  }

  override func stopTunnel(with reason: NEProviderStopReason) async {
    commandServer?.writeMessage(
      2,
      message: "(packet-tunnel): stopping, reason: \(reason.rawValue)"
    )

    stopStatusClient()
    stopTailscaleStatusSubscription()
    platformInterface.reset()

    let server = commandServer
    commandServer = nil
    // Don't wait for sing-box / Tailscale teardown. Returning lets iOS mark
    // the VPN disconnected immediately; the process is killed shortly after.
    DispatchQueue.global(qos: .userInitiated).async {
      Self.closeLibboxNow(server)
    }

    traffic.reset()
    tailscale.reset()
  }

  override func handleAppMessage(_ messageData: Data) async -> Data? {
    do {
      var options = try ExtensionStartOptions.decode(messageData)
      let command = options.removeValue(forKey: "command") as? String

      if command == "traffic" {
        return traffic.data()
      }
      if command == "tailscaleState" {
        return tailscale.data()
      }
      if command == "tailscaleLogout" {
        guard let client = LibboxNewStandaloneCommandClient() else {
          throw PacketTunnelError.commandServerUnavailable
        }
        _ = try client.tailscaleLogout(
          options["endpointTag"] as? String ?? "ts"
        )
        return try JSONSerialization.data(withJSONObject: ["success": true])
      }

      guard command == nil || command == "reload" else {
        throw PacketTunnelError.invalidMessage
      }

      let effectiveOptions = try resolveStartOptions(options)
      try applyAndPersistStartOptions(effectiveOptions)
      reasserting = true
      defer { reasserting = false }
      stopTailscaleStatusSubscription()
      try startOrReloadService()
      try startTailscaleStatusSubscription()
      return nil
    } catch {
      return error.localizedDescription.data(using: .utf8)
    }
  }

  override func sleep() async {
    commandServer?.pause()
  }

  override func wake() {
    commandServer?.wake()
  }

  func stopService() {
    guard let commandServer else {
      return
    }
    do {
      try commandServer.closeService()
    } catch {
      commandServer.writeMessage(
        3,
        message: "(packet-tunnel): stop service: \(error.localizedDescription)"
      )
    }
  }

  private static func closeLibboxNow(_ server: LibboxCommandServer?) {
    guard let server else {
      return
    }
    do {
      try server.closeService()
    } catch {
      server.writeMessage(
        3,
        message: "(packet-tunnel): stop service: \(error.localizedDescription)"
      )
    }
    do {
      try server.close()
    } catch {
      server.writeMessage(
        3,
        message: "(packet-tunnel): close command server: \(error.localizedDescription)"
      )
    }
  }

  func reloadService() async throws {
    reasserting = true
    defer { reasserting = false }
    try startOrReloadService()
  }

  private func startOrReloadService() throws {
    guard let configContent = tunnelOptions?["configContent"] as? String else {
      throw PacketTunnelError.configMissing
    }
    try commandServer?.startOrReloadService(
      configContent,
      options: LibboxOverrideOptions()
    )
  }

  private func startStatusClient() throws {
    stopStatusClient()

    let handler = PacketTunnelStatusHandler(traffic: traffic)
    let options = LibboxCommandClientOptions()
    options.addCommand(LibboxCommandLog)
    options.addCommand(LibboxCommandStatus)
    options.statusInterval = 1_000_000_000

    guard let client = LibboxNewCommandClient(handler, options) else {
      return
    }
    commandClientHandler = handler
    commandClient = client
    try client.connect()
  }

  private func stopStatusClient() {
    let client = commandClient
    commandClient = nil
    commandClientHandler = nil
    DispatchQueue.global(qos: .utility).async {
      try? client?.disconnect()
    }
  }

  private func startTailscaleStatusSubscription() throws {
    stopTailscaleStatusSubscription()
    guard let client = LibboxNewStandaloneCommandClient() else {
      return
    }
    let handler = PacketTunnelTailscaleStatusHandler(state: tailscale)
    tailscaleStatusHandler = handler
    tailscaleStatusSubscription = try client.subscribeTailscaleStatus(handler)
  }

  private func stopTailscaleStatusSubscription() {
    let subscription = tailscaleStatusSubscription
    tailscaleStatusSubscription = nil
    tailscaleStatusHandler = nil
    DispatchQueue.global(qos: .utility).async {
      try? subscription?.close()
    }
  }

  private func resolveStartOptions(
    _ startOptions: [String: NSObject]?
  ) throws -> [String: NSObject] {
    if let startOptions, startOptions["configContent"] as? String != nil {
      return startOptions
    }

    let persisted = try loadPersistedStartOptions()
    if let startOptions {
      return persisted.merging(startOptions) { _, newValue in newValue }
    }
    return persisted
  }

  private func applyAndPersistStartOptions(
    _ options: [String: NSObject]
  ) throws {
    guard options["configContent"] as? String != nil else {
      throw PacketTunnelError.configMissing
    }
    tunnelOptions = options
    guard let startOptionsURL else {
      throw PacketTunnelError.appGroupMissing
    }
    try ExtensionStartOptions.encode(options).write(to: startOptionsURL, options: .atomic)
  }

  private func loadPersistedStartOptions() throws -> [String: NSObject] {
    guard
      let startOptionsURL,
      FileManager.default.fileExists(atPath: startOptionsURL.path)
    else {
      throw PacketTunnelError.configMissing
    }
    return try ExtensionStartOptions.decode(Data(contentsOf: startOptionsURL))
  }

  private func prepareDirectories() throws -> (
    base: URL,
    working: URL,
    temporary: URL
  ) {
    var resolvedBase: URL?
    if let appGroupIdentifier = Bundle.main.object(
      forInfoDictionaryKey: "AppGroupIdentifier"
    ) as? String {
      resolvedBase = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: appGroupIdentifier
      )
    }
    if resolvedBase == nil {
      let fm = FileManager.default
      let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? fm.temporaryDirectory
      let fallback = support.appendingPathComponent("SongguoChuhaiTunnel", isDirectory: true)
      try? fm.createDirectory(at: fallback, withIntermediateDirectories: true)
      resolvedBase = fallback
    }
    guard let base = resolvedBase else {
      throw PacketTunnelError.appGroupMissing
    }

    let working = base.appendingPathComponent("Working", isDirectory: true)
    let temporary = base.appendingPathComponent("Temp", isDirectory: true)
    try FileManager.default.createDirectory(
      at: working,
      withIntermediateDirectories: true
    )
    try FileManager.default.createDirectory(
      at: temporary,
      withIntermediateDirectories: true
    )
    return (base, working, temporary)
  }

  private func setupLibbox(
    directories: (base: URL, working: URL, temporary: URL)
  ) throws {
    let options = LibboxSetupOptions()
    options.basePath = directories.base.path
    options.workingPath = directories.working.path
    options.tempPath = directories.temporary.path
    options.logMaxLines = 3_000
    #if DEBUG
    options.debug = true
    #else
    options.debug = false
    #endif
    options.crashReportSource = "NetworkExtension"
    options.oomKillerEnabled = true

    var setupError: NSError?
    let setupSucceeded = LibboxSetup(options, &setupError)
    if !setupSucceeded {
      throw setupError ?? PacketTunnelError.commandServerUnavailable
    }
    LibboxPromoteOOMDraft()
  }
}

private final class PacketTunnelTailscaleState: @unchecked Sendable {
  private let lock = NSLock()
  private var object: [String: Any] = PacketTunnelTailscaleState.emptyObject()

  func update(_ status: LibboxTailscaleStatusUpdate) {
    var selected: LibboxTailscaleEndpointStatus?
    if let iterator = status.endpoints() {
      while iterator.hasNext() {
        guard let endpoint = iterator.next() else {
          continue
        }
        if selected == nil || endpoint.endpointTag == "ts" {
          selected = endpoint
        }
        if endpoint.endpointTag == "ts" {
          break
        }
      }
    }

    guard let endpoint = selected else {
      reset()
      return
    }

    var addresses: [String] = []
    if let iterator = endpoint.self_?.tailscaleIPs() {
      while iterator.hasNext() {
        addresses.append(iterator.next())
      }
    }
    let dnsName = endpoint.self_?.dnsName ?? ""
    let deviceName = dnsName.split(separator: ".").first.map(String.init)
      ?? endpoint.self_?.hostName
      ?? ""
    let ownAddresses = Set(addresses)
    var peers: [[String: Any]] = []
    var peerIDs = Set<String>()
    if let groups = endpoint.userGroups() {
      while groups.hasNext() {
        guard let group = groups.next(), let groupPeers = group.peers() else {
          continue
        }
        while groupPeers.hasNext() {
          guard let peer = groupPeers.next() else {
            continue
          }
          var peerAddresses: [String] = []
          if let iterator = peer.tailscaleIPs() {
            while iterator.hasNext() {
              peerAddresses.append(iterator.next())
            }
          }
          if !ownAddresses.isDisjoint(with: peerAddresses) {
            continue
          }

          let peerDNSName = peer.dnsName.trimmingCharacters(
            in: CharacterSet(charactersIn: ".")
          )
          let peerName = peerDNSName.split(separator: ".").first.map(String.init)
            ?? peer.hostName
          let peerID = !peerDNSName.isEmpty
            ? peerDNSName
            : peerAddresses.first ?? "\(peerName):\(peer.os)"
          if !peerIDs.insert(peerID).inserted {
            continue
          }
          peers.append([
            "id": peerID,
            "name": peerName,
            "dnsName": peerDNSName,
            "os": peer.os,
            "online": peer.online,
            "addresses": peerAddresses,
          ])
        }
      }
    }
    peers.sort { left, right in
      let leftOnline = left["online"] as? Bool ?? false
      let rightOnline = right["online"] as? Bool ?? false
      if leftOnline != rightOnline {
        return leftOnline
      }
      let leftName = left["name"] as? String ?? ""
      let rightName = right["name"] as? String ?? ""
      return leftName.localizedCaseInsensitiveCompare(rightName) == .orderedAscending
    }
    let next: [String: Any] = [
      "available": true,
      "backendState": endpoint.backendState,
      "stateText": endpoint.stateText,
      "authUrl": endpoint.authURL,
      "networkName": endpoint.networkName,
      "deviceName": deviceName,
      "addresses": addresses,
      "peers": peers,
      "keyAuth": endpoint.keyAuth,
      "updatedAt": Date().timeIntervalSince1970 * 1_000,
    ]
    lock.withLock { object = next }
  }

  func setError(_ message: String) {
    lock.withLock {
      object["backendState"] = "Error"
      object["stateText"] = message
      object["authUrl"] = ""
      object["updatedAt"] = Date().timeIntervalSince1970 * 1_000
    }
  }

  func reset() {
    lock.withLock { object = Self.emptyObject() }
  }

  func data() -> Data {
    let snapshot = lock.withLock { object }
    return (try? JSONSerialization.data(withJSONObject: snapshot)) ?? Data()
  }

  private static func emptyObject() -> [String: Any] {
    return [
      "available": false,
      "backendState": "Stopped",
      "stateText": "",
      "authUrl": "",
      "networkName": "",
      "deviceName": "",
      "addresses": [],
      "peers": [],
      "keyAuth": false,
      "updatedAt": 0,
    ]
  }
}

private final class PacketTunnelTailscaleStatusHandler:
  NSObject,
  LibboxTailscaleStatusHandlerProtocol
{
  private let state: PacketTunnelTailscaleState

  init(state: PacketTunnelTailscaleState) {
    self.state = state
  }

  func onStatusUpdate(_ status: LibboxTailscaleStatusUpdate?) {
    guard let status else {
      return
    }
    state.update(status)
  }

  func onError(_ message: String?) {
    state.setError(message ?? "Tailscale status is unavailable.")
  }
}

private final class PacketTunnelTrafficState: @unchecked Sendable {
  private let lock = NSLock()
  private var object: [String: Any] = PacketTunnelTrafficState.emptyObject()

  func update(_ message: LibboxStatusMessage) {
    let next: [String: Any] = [
      "available": message.trafficAvailable,
      "uplink": message.uplink,
      "downlink": message.downlink,
      "uplinkTotal": message.uplinkTotal,
      "downlinkTotal": message.downlinkTotal,
      "connectionsIn": message.connectionsIn,
      "connectionsOut": message.connectionsOut,
      "memory": message.memory,
      "goroutines": message.goroutines,
      "updatedAt": Int64(Date().timeIntervalSince1970 * 1_000),
    ]
    lock.withLock { object = next }
  }

  func reset() {
    lock.withLock { object = Self.emptyObject() }
  }

  func data() -> Data {
    let snapshot = lock.withLock { object }
    return (try? JSONSerialization.data(withJSONObject: snapshot)) ?? Data()
  }

  private static func emptyObject() -> [String: Any] {
    return [
      "available": false,
      "uplink": 0,
      "downlink": 0,
      "uplinkTotal": 0,
      "downlinkTotal": 0,
      "connectionsIn": 0,
      "connectionsOut": 0,
      "memory": 0,
      "goroutines": 0,
      "updatedAt": 0,
    ]
  }
}

private final class PacketTunnelStatusHandler:
  NSObject,
  LibboxCommandClientHandlerProtocol
{
  private let traffic: PacketTunnelTrafficState

  init(traffic: PacketTunnelTrafficState) {
    self.traffic = traffic
  }

  func clearLogs() {}
  func connected() {}
  func disconnected(_ message: String?) {}
  func initializeClashMode(
    _ modeList: (any LibboxStringIteratorProtocol)?,
    currentMode: String?
  ) {}
  func setDefaultLogLevel(_ level: Int32) {}
  func updateClashMode(_ newMode: String?) {}
  func write(_ events: LibboxConnectionEvents?) {}
  func writeGroups(_ message: (any LibboxOutboundGroupIteratorProtocol)?) {}
  func writeLogs(_ messageList: (any LibboxLogIteratorProtocol)?) {
    guard let messageList else {
      return
    }
    while messageList.hasNext() {
      guard let entry = messageList.next() else {
        continue
      }
      let type: OSLogType
      switch entry.level {
      case 0, 1:
        type = .fault
      case 2:
        type = .error
      case 4:
        type = .info
      case 5, 6:
        type = .debug
      default:
        type = .default
      }
      os_log(
        "%{public}@",
        log: singboxRouteLog,
        type: type,
        entry.message
      )
    }
  }
  func writeOutbounds(
    _ message: (any LibboxOutboundGroupItemIteratorProtocol)?
  ) {}

  func writeStatus(_ message: LibboxStatusMessage?) {
    guard let message else {
      return
    }
    traffic.update(message)
  }
}
