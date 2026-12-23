import Foundation

enum ExtensionStartOptions {
  static let snapshotFileName = "start_options.plist"

  static func encode(_ options: [String: NSObject]) throws -> Data {
    return try PropertyListSerialization.data(
      fromPropertyList: options,
      format: .binary,
      options: 0
    )
  }

  static func decode(_ data: Data) throws -> [String: NSObject] {
    let plist = try PropertyListSerialization.propertyList(
      from: data,
      options: [],
      format: nil
    )
    guard let options = plist as? [String: NSObject] else {
      throw PacketTunnelError.invalidMessage
    }
    return options
  }
}

enum PacketTunnelError: Error, LocalizedError {
  case appGroupMissing
  case configMissing
  case invalidMessage
  case commandServerUnavailable
  case tunnelFileDescriptorMissing

  var errorDescription: String? {
    switch self {
    case .appGroupMissing:
      return "Packet Tunnel App Group container is unavailable."
    case .configMissing:
      return "Packet Tunnel start options do not contain configContent."
    case .invalidMessage:
      return "Packet Tunnel received an invalid app message."
    case .commandServerUnavailable:
      return "Unable to create the sing-box command server."
    case .tunnelFileDescriptorMissing:
      return "Unable to obtain the Packet Tunnel file descriptor."
    }
  }
}

func runBlocking<T>(_ block: @escaping () async throws -> T) throws -> T {
  let semaphore = DispatchSemaphore(value: 0)
  let resultBox = BlockingResultBox<T>()

  Task.detached(priority: .userInitiated) {
    do {
      resultBox.result = .success(try await block())
    } catch {
      resultBox.result = .failure(error)
    }
    semaphore.signal()
  }

  semaphore.wait()
  return try resultBox.result.get()
}

private final class BlockingResultBox<T>: @unchecked Sendable {
  var result: Result<T, Error>!
}
