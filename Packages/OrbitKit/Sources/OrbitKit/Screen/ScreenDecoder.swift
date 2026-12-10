import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import os

public struct DecodedFrame: @unchecked Sendable { // CVPixelBuffer is immutable once decoded
    public let pixelBuffer: CVPixelBuffer
    public let ptsUs: UInt64
    /// Time from the frame leaving the network queue to the decoded buffer, in ms.
    public let decodeMs: Double
}

/// H.264 or HEVC `ScreenFrame`s to native bi-planar video buffers with a hardware `VTDecompressionSession`.
/// After any error, and until a keyframe decodes, frames are dropped and `onNeedKeyframe` fires once (again after 1 s if still waiting),
/// so the caller can send `keyframe_req`. Output of frames submitted before the error is discarded.
public final class ScreenDecoder: @unchecked Sendable { // all state behind `lock`; VT callbacks come from its own threads
    private struct State: @unchecked Sendable {
        var parameterSets: [UInt8: Data] = [:]
        var invalidated = false
        var format: CMVideoFormatDescription?
        var session: VTDecompressionSession?
        var awaitingKey = true
        var generation = 0
        var lastRequest: ContinuousClock.Instant?
        var dropped = 0, errors = 0
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let codec: ScreenCodec
    private let onFrame: @Sendable (DecodedFrame) -> Void
    private let onNeedKeyframe: @Sendable (String) -> Void
    private let log = Logger(subsystem: "com.tenasia.orbit", category: "screen")

    public init(codec: ScreenCodec = .h264, onFrame: @escaping @Sendable (DecodedFrame) -> Void, onNeedKeyframe: @escaping @Sendable (String) -> Void) {
        self.codec = codec
        self.onFrame = onFrame; self.onNeedKeyframe = onNeedKeyframe
    }

    public var counters: (dropped: Int, errors: Int) { lock.withLock { ($0.dropped, $0.errors) } }

    /// Drops everything decoded so far and waits for the next keyframe (queue overflow, decode error).
    public func needKeyframe(_ why: String) {
        let ask = lock.withLock { s -> Bool in
            s.awaitingKey = true; s.generation += 1
            return request(&s)
        }
        if ask { onNeedKeyframe(why) }
    }

    private func request(_ s: inout State) -> Bool {
        let now = ContinuousClock.now
        if let last = s.lastRequest, now - last < .seconds(1) { return false }
        s.lastRequest = now
        return true
    }

    private struct Box: @unchecked Sendable { let session: VTDecompressionSession? }

    public func invalidate() {
        let old = lock.withLock { s -> Box in defer { s.session = nil; s.format = nil; s.invalidated = true; s.generation += 1 }; return Box(session: s.session) }
        if let old = old.session { VTDecompressionSessionInvalidate(old) }
    }

    public func decode(_ frame: ScreenFrame, queuedAt: ContinuousClock.Instant = .now) {
        let required: [UInt8] = codec == .h264 ? [7, 8] : [32, 33, 34]
        let delimiter: UInt8 = codec == .h264 ? 9 : 35
        var sets: [UInt8: Data] = [:]
        let nals = AnnexB.nalUnits(frame.payload).filter { nal in
            guard let byte = nal.first else { return false }
            let type = codec == .h264 ? byte & 0x1F : (byte >> 1) & 0x3F
            if required.contains(type) { sets[type] = nal; return false }
            return type != delimiter
        }
        if !sets.isEmpty { updateParameterSets(sets, required: required) }
        guard frame.type != .config, !nals.isEmpty else { return }

        enum Action: @unchecked Sendable { case drop(String?), decode(VTDecompressionSession, CMVideoFormatDescription, Int) }
        let action = lock.withLock { s -> Action in
            guard !s.invalidated else { return .drop(nil) }
            if frame.type == .keyframe {
                guard let format = s.format else { s.dropped += 1; s.awaitingKey = true; return .drop(request(&s) ? "keyframe without parameter sets" : nil) }
                if s.session == nil { // new or changed parameter sets
                    var out: VTDecompressionSession?
                    let spec = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true] as CFDictionary
                    let attrs = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] as CFDictionary
                    let st = VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: spec,
                                                          imageBufferAttributes: attrs, outputCallback: nil, decompressionSessionOut: &out)
                    guard st == noErr, let out else { s.errors += 1; s.awaitingKey = true; return .drop(request(&s) ? "decoder create failed (\(st))" : nil) }
                    s.session = out
                }
                s.awaitingKey = false; s.lastRequest = nil
            }
            guard !s.awaitingKey, let session = s.session, let format = s.format else {
                s.dropped += 1
                return .drop(request(&s) ? "waiting for a keyframe" : nil)
            }
            return .decode(session, format, s.generation)
        }
        guard case let .decode(session, format, generation) = action else {
            if case .drop(let why?) = action { onNeedKeyframe(why) }
            return
        }

        let avcc = AnnexB.avcc(nals)
        var block: CMBlockBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: Int64(clamping: frame.ptsUs), timescale: 1_000_000), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let ok = avcc.withUnsafeBytes { raw -> Bool in
            guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: raw.count, blockAllocator: nil, customBlockSource: nil,
                                                     offsetToData: 0, dataLength: raw.count, flags: 0, blockBufferOut: &block) == noErr, let block,
                  CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: raw.count) == noErr else { return false }
            return CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
                                             sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr
        }
        guard ok, let sample else { return fail("cannot wrap the frame", generation) }

        // The receiver already owns a bounded queue on a background worker. Do not queue a second copy inside VideoToolbox.
        let sink = onFrame
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { [weak self] st, _, image, pts, _ in
            guard let self else { return }
            guard st == noErr, let image else { return self.fail("decode error \(st)", generation) }
            guard self.lock.withLock({ $0.generation == generation }) else { return } // stale: submitted before an error
            sink(DecodedFrame(pixelBuffer: image, ptsUs: UInt64(max(0, pts.convertScale(1_000_000, method: .default).value)),
                              decodeMs: ms(ContinuousClock.now - queuedAt)))
        }
        if status != noErr { fail("decode submit error \(status)", generation) }
    }

    private func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }

    private func updateParameterSets(_ updates: [UInt8: Data], required: [UInt8]) {
        lock.withLock { s in
            guard !s.invalidated, updates.contains(where: { s.parameterSets[$0.key] != $0.value }) else { return }
            s.parameterSets.merge(updates) { _, new in new }
            let sets = required.compactMap { s.parameterSets[$0] }
            guard sets.count == required.count else { return }
            var fd: CMVideoFormatDescription?
            let lengths = sets.map(\.count)
            let bytes = Data(sets.joined())
            let status = bytes.withUnsafeBytes { raw in
                let base = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                var offset = 0
                let pointers = lengths.map { size in
                    defer { offset += size }
                    return base.advanced(by: offset)
                }
                switch codec {
                case .h264:
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count,
                        parameterSetPointers: pointers, parameterSetSizes: lengths, nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
                case .hevc:
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count,
                        parameterSetPointers: pointers, parameterSetSizes: lengths, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fd)
                }
            }
            s.awaitingKey = true
            s.generation += 1
            let old = Box(session: s.session)
            s.format = status == noErr ? fd : nil
            s.session = nil
            if old.session != nil {
                DispatchQueue.global().async { if let session = old.session { VTDecompressionSessionInvalidate(session) } }
            }
        }
    }

    private func fail(_ why: String, _ generation: Int) {
        let ask = lock.withLock { s -> Bool in
            guard s.generation == generation else { return false } // an older error already reset us
            s.errors += 1; s.awaitingKey = true; s.generation += 1
            return request(&s)
        }
        log.error("screen decode: \(why, privacy: .public)")
        if ask { onNeedKeyframe(why) }
    }
}
