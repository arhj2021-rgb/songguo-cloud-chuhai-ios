import Foundation

// Minimal static-location stubs for the trajectory/joystick driver surface referenced by
// AccessoryLocationSession. Songguo's integration only needs a fixed target coordinate, so
// these drivers are never instantiated; keeping the API surface lets the upstream session
// code remain nearly verbatim.

public struct TrajectoryProgress: Equatable, Sendable {
    public init() {}
}

public struct JoystickProgress: Equatable, Sendable {
    public init() {}
}

public struct TrajectoryStep: Sendable {
    public let location: TargetLocation
    public let progress: TrajectoryProgress
    public let didTeleportLap: Bool
}

public enum RouteTransportPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case walking, running, cycling, driving
    public var id: String { rawValue }
}

public enum RouteLoopMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case once, roundTrip, loop
    public var id: String { rawValue }
}

public final class TrajectoryDriver: @unchecked Sendable {
    public init() {}
    public func currentTargetLocation() -> TargetLocation? { nil }
    public func isWaitingForLock() -> Bool { false }
    public func releaseStartLock() -> Bool { false }
    public func holdForRelock() -> Bool { false }
    public func setPaused(_ paused: Bool) {}
    public func setTargetSpeed(_ mps: Double) {}
    public func setPreset(_ preset: RouteTransportPreset) {}
    public func setLoopMode(_ mode: RouteLoopMode) {}
    public func setRealisticMotionEnabled(_ enabled: Bool) {}
    public func setBriefStopsEnabled(_ enabled: Bool) {}
    public func advance(toMonotonicTime: TimeInterval, stationaryJitter: Bool) -> TrajectoryStep {
        TrajectoryStep(
            location: TargetLocation(latitude: 0, longitude: 0),
            progress: TrajectoryProgress(),
            didTeleportLap: false
        )
    }
}

public final class JoystickDriver: @unchecked Sendable {
    public init() {}
    public func currentTargetLocation() -> TargetLocation? { nil }
    public func isWaitingForLock() -> Bool { false }
    public func releaseStartLock() -> Bool { false }
    public func holdForRelock() -> Bool { false }
    public func setRealisticMotionEnabled(_ enabled: Bool) {}
    public func setInput(magnitude: Double, headingDegrees: Double?) -> Bool { false }
    public func setMaxSpeed(_ mps: Double) {}
    public func setCruiseLocked(_ locked: Bool) {}
    public func updateAltitude(_ altitude: Double) {}
    public func isActivelyMoving() -> Bool { false }
    public func advance(toMonotonicTime: TimeInterval, stationaryJitter: Bool) -> (location: TargetLocation, progress: JoystickProgress) {
        (TargetLocation(latitude: 0, longitude: 0), JoystickProgress())
    }
}