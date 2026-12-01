#if DEBUG
import CoreVideo
import OrbitKit

/// Debug-only capture substitute. Never captures desktop content or asks for screen permission.
@MainActor final class TestPatternCapture: ScreenSource {
    private var producing: Task<Void, Never>?

    func start(frame: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
               ended: @escaping @Sendable (String) -> Void) async throws {
        producing = Task.detached {
            let synth = SyntheticScreen(width: 640, height: 480)
            let start = ContinuousClock.now
            for number in 0..<120 {
                let elapsed = number * 1_000_000 / 30
                do { try await Task.sleep(until: start + .microseconds(elapsed), clock: .continuous) }
                catch { return }
                if let buffer = synth.makeFrame(number: UInt32(number), sendMs: FrameStamp.nowMs()) {
                    frame(buffer, UInt64(elapsed))
                }
            }
        }
    }

    func stop() { producing?.cancel(); producing = nil }
}
#endif
