import AVFoundation
import AppKit

/// Layer-hosting view for decoded frames. `present` may be called from any thread.
open class ScreenPreviewView: NSView, @unchecked Sendable {
    private let video = AVSampleBufferDisplayLayer()
    nonisolated(unsafe) private let renderer: AVSampleBufferVideoRenderer
    public override init(frame: NSRect) {
        renderer = video.sampleBufferRenderer
        super.init(frame: frame)
        video.videoGravity = .resizeAspect
        video.backgroundColor = NSColor.black.cgColor
        layer = video
        wantsLayer = true
    }
    public required init?(coder: NSCoder) { nil }

    @discardableResult
    nonisolated public func present(_ pixelBuffer: CVPixelBuffer) -> Bool {
        if renderer.status == .failed { renderer.flush() }
        guard renderer.isReadyForMoreMediaData else { return false }
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescriptionOut: &format) == noErr, let format else { return false }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] else { return false }
        attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true // no timebase: show each frame as soon as it is decoded
        renderer.enqueue(sample)
        return true
    }
}
