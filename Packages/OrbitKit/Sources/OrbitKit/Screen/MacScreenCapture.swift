import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit

/// Captures only the display or single window represented by the user's system-picker filter.
@MainActor public final class MacScreenCapture: ScreenSource {
    public let width: Int, height: Int, fps: Int
    private let filter: SCContentFilter
    private var stream: SCStream?
    private var output: Output?
    private let onStop: @MainActor () -> Void

    public init(filter: SCContentFilter, fps: Int = 30, maxDimension: Int = 1920, onStop: @escaping @MainActor () -> Void = {}) {
        self.filter = filter
        self.fps = fps
        self.onStop = onStop
        let size = filter.contentRect.size
        let scale = Double(filter.pointPixelScale)
        let ratio = min(scale, Double(maxDimension) / max(size.width, size.height, 1))
        width = max(16, Int(size.width * ratio) & ~1)
        height = max(16, Int(size.height * ratio) & ~1)
    }

    public func start(frame: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
                      ended: @escaping @Sendable (String) -> Void) async throws {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(fps))
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.capturesAudio = false
        let output = Output(frame: frame, ended: ended)
        let capture = SCStream(filter: filter, configuration: config, delegate: output)
        try capture.addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: "orbit.screen.capture"))
        self.output = output
        stream = capture
        try await capture.startCapture()
        if stream !== capture {
            try? await capture.stopCapture()
            throw CancellationError()
        }
    }

    public func stop() {
        let capture = stream
        let currentOutput = output
        stream = nil
        output = nil
        if let capture, let currentOutput {
            try? capture.removeStreamOutput(currentOutput, type: .screen)
            Task { try? await capture.stopCapture() }
        }
        onStop()
    }

    private final class Output: NSObject, SCStreamDelegate, SCStreamOutput {
        let frame: @Sendable (CVPixelBuffer, UInt64) -> Void
        let ended: @Sendable (String) -> Void

        init(frame: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void, ended: @escaping @Sendable (String) -> Void) {
            self.frame = frame
            self.ended = ended
        }

        func stream(_ stream: SCStream, didStopWithError error: any Error) { ended(error.localizedDescription) }
        func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen, let pixels = sampleBuffer.imageBuffer,
                  let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
            let pts = sampleBuffer.presentationTimeStamp.convertScale(1_000_000, method: .default)
            guard pts.isNumeric else { return }
            frame(pixels, UInt64(max(0, pts.value)))
        }
    }
}
