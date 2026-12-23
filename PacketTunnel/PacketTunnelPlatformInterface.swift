import Foundation
import Libbox
import Network
import NetworkExtension

final class PacketTunnelPlatformInterface:
  NSObject,
  LibboxPlatformInterfaceProtocol,
  LibboxCommandServerHandlerProtocol
{
  private weak var provider: PacketTunnelProvider?
  private var networkSettings: NEPacketTunnelNetworkSettings?
  private var pathMonitor: NWPathMonitor?

  init(provider: PacketTunnelProvider) {
    self.provider = provider
  }

  func openTun(
    _ options: LibboxTunOptionsProtocol?,
    ret0_: UnsafeMutablePointer<Int32>?
  ) throws {
    try runBlocking { [weak self] in
      guard let self else {
        throw PacketTunnelError.tunnelFileDescriptorMissing
      }
      try await self.openTunAsync(options, ret0: ret0_)
    }
  }

  private func openTunAsync(
    _ options: LibboxTunOptionsProtocol?,
    ret0: UnsafeMutablePointer<Int32>?
  ) async throws {
    guard let provider, let options, let ret0 else {
      throw PacketTunnelError.tunnelFileDescriptorMissing
    }

    let settings = try makeNetworkSettings(options)
    networkSettings = settings
    try await provider.setTunnelNetworkSettings(settings)

    if let fileDescriptor = provider.packetFlow.value(
      forKeyPath: "socket.fileDescriptor"
    ) as? Int32 {
      ret0.pointee = fileDescriptor
      return
    }

    let fileDescriptor = LibboxGetTunnelFileDescriptor()
    guard fileDescriptor >= 0 else {
      throw PacketTunnelError.tunnelFileDescriptorMissing
    }
    ret0.pointee = fileDescriptor
  }

  private func makeNetworkSettings(
    _ options: LibboxTunOptionsProtocol
  ) throws -> NEPacketTunnelNetworkSettings {
    let settings = NEPacketTunnelNetworkSettings(
      tunnelRemoteAddress: "127.0.0.1"
    )

    if options.getAutoRoute() {
      settings.mtu = NSNumber(value: max(options.getMTU(), 1_280))

      if let dnsIterator = try? options.getDNSServerAddress() {
        let servers = stringValues(dnsIterator)
        if !servers.isEmpty {
          let dns = NEDNSSettings(servers: servers)
          dns.matchDomains = [""]
          settings.dnsSettings = dns
        }
      }

      let ipv4Addresses = routePrefixes(options.getInet4Address())
      if !ipv4Addresses.isEmpty {
        let ipv4 = NEIPv4Settings(
          addresses: ipv4Addresses.map(\.address),
          subnetMasks: ipv4Addresses.map(\.mask)
        )
        let included = ipv4Routes(options.getInet4RouteAddress())
        ipv4.includedRoutes = included.isEmpty ? [.default()] : included
        ipv4.excludedRoutes = ipv4Routes(
          options.getInet4RouteExcludeAddress()
        )
        settings.ipv4Settings = ipv4
      }

      let ipv6Addresses = routePrefixes(options.getInet6Address())
      if !ipv6Addresses.isEmpty {
        let ipv6 = NEIPv6Settings(
          addresses: ipv6Addresses.map(\.address),
          networkPrefixLengths: ipv6Addresses.map {
            NSNumber(value: $0.prefix)
          }
        )
        let included = ipv6Routes(options.getInet6RouteAddress())
        ipv6.includedRoutes = included.isEmpty ? [.default()] : included
        ipv6.excludedRoutes = ipv6Routes(
          options.getInet6RouteExcludeAddress()
        )
        settings.ipv6Settings = ipv6
      }
    }

    if options.isHTTPProxyEnabled() {
      let proxy = NEProxySettings()
      let proxyServer = NEProxyServer(
        address: options.getHTTPProxyServer(),
        port: Int(options.getHTTPProxyServerPort())
      )
      proxy.httpServer = proxyServer
      proxy.httpsServer = proxyServer
      if provider?.systemProxyEnabled == true {
        proxy.httpEnabled = true
        proxy.httpsEnabled = true
      }

      let bypassDomains = stringValues(
        options.getHTTPProxyBypassDomain()
      )
      if !bypassDomains.isEmpty {
        proxy.exceptionList = bypassDomains
      }
      let matchDomains = stringValues(options.getHTTPProxyMatchDomain())
      if !matchDomains.isEmpty {
        proxy.matchDomains = matchDomains
      }
      settings.proxySettings = proxy
    }

    return settings
  }

  func startDefaultInterfaceMonitor(
    _ listener: LibboxInterfaceUpdateListenerProtocol?
  ) throws {
    guard let listener else {
      return
    }

    let monitor = NWPathMonitor()
    pathMonitor?.cancel()
    pathMonitor = monitor

    let initialUpdate = DispatchSemaphore(value: 0)
    var waitingForInitialUpdate = true
    monitor.pathUpdateHandler = { [weak self] path in
      self?.updateDefaultInterface(listener, path: path)
      if waitingForInitialUpdate {
        waitingForInitialUpdate = false
        initialUpdate.signal()
      }
    }
    monitor.start(queue: DispatchQueue.global(qos: .userInitiated))
    if initialUpdate.wait(timeout: .now() + 1) == .timedOut {
      updateDefaultInterface(listener, path: monitor.currentPath)
    }
  }

  private func updateDefaultInterface(
    _ listener: LibboxInterfaceUpdateListenerProtocol,
    path: Network.NWPath
  ) {
    guard
      path.status != .unsatisfied,
      let networkInterface = path.availableInterfaces.first
    else {
      listener.updateDefaultInterface(
        "",
        interfaceIndex: -1,
        isExpensive: false,
        isConstrained: false
      )
      return
    }

    listener.updateDefaultInterface(
      networkInterface.name,
      interfaceIndex: Int32(networkInterface.index),
      isExpensive: path.isExpensive,
      isConstrained: path.isConstrained
    )
  }

  func closeDefaultInterfaceMonitor(
    _ listener: LibboxInterfaceUpdateListenerProtocol?
  ) throws {
    pathMonitor?.cancel()
    pathMonitor = nil
  }

  func getInterfaces() throws -> LibboxNetworkInterfaceIteratorProtocol {
    guard let pathMonitor else {
      return NetworkInterfaceArray([])
    }

    let interfaces = pathMonitor.currentPath.availableInterfaces.map {
      networkInterface -> LibboxNetworkInterface in
      let result = LibboxNetworkInterface()
      result.name = networkInterface.name
      result.index = Int32(networkInterface.index)
      switch networkInterface.type {
      case .wifi:
        result.type = LibboxInterfaceTypeWIFI
      case .cellular:
        result.type = LibboxInterfaceTypeCellular
      case .wiredEthernet:
        result.type = LibboxInterfaceTypeEthernet
      default:
        result.type = LibboxInterfaceTypeOther
      }
      return result
    }
    return NetworkInterfaceArray(interfaces)
  }

  func clearDNSCache() {
    guard let provider, let networkSettings else {
      return
    }
    try? runBlocking {
      provider.reasserting = true
      defer { provider.reasserting = false }
      try await provider.setTunnelNetworkSettings(nil)
      try await provider.setTunnelNetworkSettings(networkSettings)
    }
  }

  func autoDetectControl(_ fd: Int32) throws {}

  func usePlatformAutoDetectControl() -> Bool {
    return false
  }

  func connectSSHAgent(_ ret0_: UnsafeMutablePointer<Int32>?) throws {
    ret0_?.pointee = -1
    throw unsupportedFeature("SSH agent")
  }

  func usePlatformShell() -> Bool {
    return false
  }

  func checkPlatformShell() throws {
    throw unsupportedFeature("platform shell")
  }

  func lookupUser(_ username: String?) throws -> LibboxPlatformUser {
    throw unsupportedFeature("user lookup")
  }

  func openShellSession(
    _ user: LibboxPlatformUser?,
    command: String?,
    environ: (any LibboxStringIteratorProtocol)?,
    term: String?,
    rows: Int32,
    cols: Int32
  ) throws -> any LibboxShellSessionProtocol {
    throw unsupportedFeature("shell session")
  }

  func usePlatformBridge() -> Bool {
    return false
  }

  func createBridge(
    _ options: LibboxBridgeOptions?
  ) throws -> any LibboxBridgeSessionProtocol {
    throw unsupportedFeature("network bridge")
  }

  func readSystemSSHHostKey(_ error: NSErrorPointer) -> String {
    error?.pointee = unsupportedFeature("system SSH host key")
    return ""
  }

  func lookupSFTPServer(_ error: NSErrorPointer) -> String {
    error?.pointee = unsupportedFeature("SFTP server")
    return ""
  }

  func tailscaleHostname() -> String {
    return ProcessInfo.processInfo.hostName
  }

  func findConnectionOwner(
    _ ipProtocol: Int32,
    sourceAddress: String?,
    sourcePort: Int32,
    destinationAddress: String?,
    destinationPort: Int32
  ) throws -> LibboxConnectionOwner {
    throw NSError(
      domain: "PacketTunnelPlatformInterface",
      code: -1,
      userInfo: [NSLocalizedDescriptionKey: "Connection owner lookup is unavailable on iOS."]
    )
  }

  func includeAllNetworks() -> Bool {
    return provider?.includeAllNetworks ?? false
  }

  func localDNSTransport() -> (any LibboxLocalDNSTransportProtocol)? {
    return nil
  }

  func readWIFIState() -> LibboxWIFIState? {
    return nil
  }

  func registerMyInterface(_ name: String?) {}

  func send(_ notification: LibboxNotification?) throws {}

  func cancelNotification(_ identifier: String?, typeID: Int32) throws {}

  func startNeighborMonitor(
    _ listener: LibboxNeighborUpdateListenerProtocol?
  ) throws {}

  func closeNeighborMonitor(
    _ listener: LibboxNeighborUpdateListenerProtocol?
  ) throws {}

  func systemCertificates() -> (any LibboxStringIteratorProtocol)? {
    return nil
  }

  func underNetworkExtension() -> Bool {
    return true
  }

  func useProcFS() -> Bool {
    return false
  }

  func getSystemProxyStatus() throws -> LibboxSystemProxyStatus {
    let status = LibboxSystemProxyStatus()
    guard
      let proxy = networkSettings?.proxySettings,
      proxy.httpServer != nil
    else {
      return status
    }
    status.available = true
    status.enabled = proxy.httpEnabled
    return status
  }

  func setSystemProxyEnabled(_ enabled: Bool) throws {
    guard
      let provider,
      let settings = networkSettings,
      let proxy = settings.proxySettings,
      proxy.httpServer != nil
    else {
      return
    }
    proxy.httpEnabled = enabled
    proxy.httpsEnabled = enabled
    settings.proxySettings = proxy
    try runBlocking {
      try await provider.setTunnelNetworkSettings(settings)
    }
  }

  func serviceReload() throws {
    guard let provider else {
      return
    }
    try runBlocking {
      try await provider.reloadService()
    }
  }

  func serviceStop() throws {
    provider?.stopService()
  }

  func triggerNativeCrash() throws {
    fatalError("sing-box requested a native crash")
  }

  func writeDebugMessage(_ message: String?) {
    guard let message, !message.isEmpty else {
      return
    }
    NSLog("[PacketTunnel] %@", message)
  }

  func reset() {
    networkSettings = nil
    pathMonitor?.cancel()
    pathMonitor = nil
  }

  private func stringValues(
    _ iterator: LibboxStringIteratorProtocol?
  ) -> [String] {
    guard let iterator else {
      return []
    }
    var values: [String] = []
    while iterator.hasNext() {
      values.append(iterator.next())
    }
    return values
  }

  private func routePrefixes(
    _ iterator: LibboxRoutePrefixIteratorProtocol?
  ) -> [RoutePrefix] {
    guard let iterator else {
      return []
    }
    var values: [RoutePrefix] = []
    while iterator.hasNext() {
      guard let prefix = iterator.next() else {
        continue
      }
      values.append(
        RoutePrefix(
          address: prefix.address(),
          mask: prefix.mask(),
          prefix: prefix.prefix()
        )
      )
    }
    return values
  }

  private func ipv4Routes(
    _ iterator: LibboxRoutePrefixIteratorProtocol?
  ) -> [NEIPv4Route] {
    return routePrefixes(iterator).map {
      NEIPv4Route(destinationAddress: $0.address, subnetMask: $0.mask)
    }
  }

  private func ipv6Routes(
    _ iterator: LibboxRoutePrefixIteratorProtocol?
  ) -> [NEIPv6Route] {
    return routePrefixes(iterator).map {
      NEIPv6Route(
        destinationAddress: $0.address,
        networkPrefixLength: NSNumber(value: $0.prefix)
      )
    }
  }

  private struct RoutePrefix {
    let address: String
    let mask: String
    let prefix: Int32
  }

  private func unsupportedFeature(_ name: String) -> NSError {
    return NSError(
      domain: "PacketTunnelPlatformInterface",
      code: -1,
      userInfo: [
        NSLocalizedDescriptionKey: "\(name) is unavailable on this platform.",
      ]
    )
  }
}

private final class NetworkInterfaceArray:
  NSObject,
  LibboxNetworkInterfaceIteratorProtocol
{
  private var iterator: IndexingIterator<[LibboxNetworkInterface]>
  private var nextValue: LibboxNetworkInterface?

  init(_ values: [LibboxNetworkInterface]) {
    iterator = values.makeIterator()
  }

  func hasNext() -> Bool {
    nextValue = iterator.next()
    return nextValue != nil
  }

  func next() -> LibboxNetworkInterface? {
    return nextValue
  }
}
