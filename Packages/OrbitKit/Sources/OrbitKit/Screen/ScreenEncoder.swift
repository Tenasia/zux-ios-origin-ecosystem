import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import os

/// Real-time H.264 encoder producing §6 frames: SPS/PPS as a `config` frame before every keyframe, Annex-B payloads, no B-frames,
/// no frame delay. Stands in for the Android encoder in `orbit-sim screen` and the tests.
public final class ScreenEncoder: @unchecked Sendable { // `session` is thread-safe; the flag is behind a lock
    private var session: VTCompressionSession?
    private let forceKey = OSAllocatedUnfairLock(initialState: true) // the first frame is always a keyframe
    private let onFrame: @Sendable (ScreenFrame) -> Void

    public init(width: Int, height: Int, fps: Int, keyframeSeconds: Double = 2, onFrame: @escaping @Sendable (ScreenFrame) -> Void) throws {
        self.onFrame = onFrame
        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
                                            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard st == noErr, let s else { throw EncoderError.vt("create", st) }
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_Baseline_AutoLevel,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_MaxFrameDelayCount: 0,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: Int(Double(fps) * keyframeSeconds),
            kVTCompressionPropertyKey_AverageBitRate: width * height * fps / 6,
        ]
        let sp = VTSessionSetProperties(s, propertyDictionary: props as CFDictionary)
        guard sp == noErr else { throw EncoderError.vt("properties", sp) }
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
    }

    public enum EncoderError: Error { case vt(String, OSStatus) }

    /// The next frame becomes a keyframe (after `keyframe_req`).
    public func requestKeyframe() { forceKey.withLock { $0 = true } }

    public func encode(_ pixelBuffer: CVPixelBuffer, ptsUs: UInt64) {
        guard let session else { return }
        let force = forceKey.withLock { v -> Bool in defer { v = false }; return v }
        let props = force ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let sink = onFrame
        VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: CMTime(value: Int64(ptsUs), timescale: 1_000_000),
                                        duration: .invalid, frameProperties: props, infoFlagsOut: nil) { status, _, sample in
            guard status == noErr, let sample, let data = sample.dataBuffer else { return }
            let pts = UInt64(max(0, sample.presentationTimeStamp.convertScale(1_000_000, method: .default).value))
            let notSync = ((CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            if !notSync, let fd = sample.formatDescription {
                var sets: [Data] = []
                var count = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for i in 0..<count {
                    var p: UnsafePointer<UInt8>?, n = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let p {
                        sets.append(Data(bytes: p, count: n))
                    }
                }
                sink(ScreenFrame(type: .config, ptsUs: pts, payload: AnnexB.annexB(sets)))
            }
            var avcc = Data(count: CMBlockBufferGetDataLength(data))
            _ = avcc.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
            sink(ScreenFrame(type: notSync ? .frame : .keyframe, ptsUs: pts, payload: AnnexB.annexB(fromAVCC: avcc)))
        }
    }

    public func finish() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }
}
