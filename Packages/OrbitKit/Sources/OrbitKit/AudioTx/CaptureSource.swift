import Foundation

/// Mirror: the Mac keeps playing what it sends. Move: the tapped audio is muted locally, so only the device plays it.
public enum TapMode: String, Sendable, CaseIterable { case mirror, move }

public enum TapFailure: Error, Equatable, Sendable {
    case permissionDenied
    case unavailable(String)
    public var text: String {
        switch self {
        case .permissionDenied: "System Audio Recording permission is missing"
        case .unavailable(let why): why
        }
    }
}

public enum CaptureEvent: Sendable, Equatable {
    /// First non-silent sample seen: capture is working, so the permission is granted.
    case signal
    case failure(TapFailure)
}

/// Where the Mac's audio comes from. `deliver` receives exactly 1920 bytes (10 ms of 48 kHz s16le stereo) per call, in order,
/// off the real-time thread, paced by the capture clock. `stop()` is idempotent.
public protocol CaptureSource: AnyObject, Sendable {
    func start(mode: TapMode, deliver: @escaping @Sendable (Data) -> Void, onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws
    func stop()
}
