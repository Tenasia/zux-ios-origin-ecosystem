import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import os

/// Real-time H.264 or HEVC encoder producing §6 frames: parameter sets as a `config` frame before every keyframe, Annex-B payloads, no B-frames,
/// no frame delay. Stands in for the Android encoder in `orbit-sim screen` and the tests.
public final class ScreenEncoder: @unchecked Sendable { // `session` is thread-safe; the flag is behind a lock
    private var session: VTCompressionSession?
    private let forceKey = OSAllocatedUnfairLock(initialState: true) // the first frame is always a keyframe
    private let onFrames: @Sendable ([ScreenFrame]) -> Void
    private let codec: ScreenCodec

    public convenience init(width: Int, height: Int, fps: Int, codec: ScreenCodec = .h264, keyframeSeconds: Double = 2,
                            onFrame: @escaping @Sendable (ScreenFrame) -> Void) throws {
        try self.init(width: width, height: height, fps: fps, codec: codec, keyframeSeconds: keyframeSeconds,
                      onFrames: { $0.forEach(onFrame) })
    }

    init(width: Int, height: Int, fps: Int, codec: ScreenCodec, keyframeSeconds: Double = 2,
         onFrames: @escaping @Sendable ([ScreenFrame]) -> Void) throws {
        self.onFrames = onFrames
        self.codec = codec
        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC,
                                            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard st == noErr, let s else { throw EncoderError.vt("create", st) }
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_ProfileLevel: codec == .h264 ? kVTProfileLevel_H264_Baseline_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_MaxFrameDelayCount: 0,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: Int(Double(fps) * keyframeSeconds),
            kVTCompressionPropertyKey_AverageBitRate: width * height * fps / 6,
        ]
        let sp = VTSessionSetProperties(s, propertyDictionary: props as CFDictionary)
        guard sp == noErr else { throw EncoderError.vt("properties", sp) }
        let prepared = VTCompressionSessionPrepareToEncodeFrames(s)
        guard prepared == noErr else { throw EncoderError.vt("prepare", prepared) }
        session = s
    }

    public enum EncoderError: Error { case vt(String, OSStatus) }

    /// The next frame becomes a keyframe (after `keyframe_req`).
    public func requestKeyframe() { forceKey.withLock { $0 = true } }

    public func encode(_ pixelBuffer: CVPixelBuffer, ptsUs: UInt64) {
        guard let session else { return }
        let force = forceKey.withLock { v -> Bool in defer { v = false }; return v }
        let props = force ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let sink = onFrames, codec = codec
        VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: CMTime(value: Int64(ptsUs), timescale: 1_000_000),
                                        duration: .invalid, frameProperties: props, infoFlagsOut: nil) { status, _, sample in
            guard status == noErr, let sample, let data = sample.dataBuffer else { return }
            let pts = UInt64(max(0, sample.presentationTimeStamp.convertScale(1_000_000, method: .default).value))
            let notSync = ((CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            var frames: [ScreenFrame] = []
            if !notSync, let fd = sample.formatDescription {
                var sets: [Data] = []
                var count = 0
                _ = Self.parameterSet(codec, fd, 0, nil, nil, &count)
                for i in 0..<count {
                    var pointer: UnsafePointer<UInt8>?, size = 0
                    if Self.parameterSet(codec, fd, i, &pointer, &size, nil) == noErr, let pointer {
                        sets.append(Data(bytes: pointer, count: size))
                    }
                }
                if !sets.isEmpty { frames.append(ScreenFrame(type: .config, ptsUs: pts, payload: AnnexB.annexB(sets))) }
            }
            var avcc = Data(count: CMBlockBufferGetDataLength(data))
            guard !avcc.isEmpty, avcc.withUnsafeMutableBytes({
                CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
            }) == noErr else { return }
            frames.append(ScreenFrame(type: notSync ? .frame : .keyframe, ptsUs: pts, payload: AnnexB.annexB(fromAVCC: avcc)))
            sink(frames)
        }
    }

    private static func parameterSet(_ codec: ScreenCodec, _ format: CMVideoFormatDescription, _ index: Int,
                                     _ pointer: UnsafeMutablePointer<UnsafePointer<UInt8>?>?, _ size: UnsafeMutablePointer<Int>?,
                                     _ count: UnsafeMutablePointer<Int>?) -> OSStatus {
        switch codec {
        case .h264:
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: pointer,
                                                               parameterSetSizeOut: size, parameterSetCountOut: count, nalUnitHeaderLengthOut: nil)
        case .hevc:
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: pointer,
                                                               parameterSetSizeOut: size, parameterSetCountOut: count, nalUnitHeaderLengthOut: nil)
        }
    }

    deinit { finish() }

    public func finish() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }
}
