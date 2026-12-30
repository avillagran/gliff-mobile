import CoreMedia
import Foundation
import QuartzCore
import VideoToolbox

/// A decoded picture: the main stream, and the second one with the rest of
/// the colour when the server sends it.
struct Picture {
    let main: CVPixelBuffer
    let aux: CVPixelBuffer?
    let info: StreamInfo
}

/// Decodes a session's video on the media engine. Fed from the session's
/// thread; pictures come out on VideoToolbox's.
final class VideoDecoder {
    /// The picture, and how long decoding it took in seconds.
    var onPicture: ((UInt64, Picture, Double) -> Void)?
    /// A frame that will never be shown.
    var onSkipped: ((UInt64) -> Void)?
    /// The stream cannot go on without a keyframe.
    var onLost: (() -> Void)?

    private let main = StreamDecoder()
    private let aux = StreamDecoder()
    private let lock = NSLock()
    private var info: StreamInfo?
    /// After a failure nothing decodes until the next keyframe.
    private var waitingForKeyframe = true

    func configure(_ info: StreamInfo) {
        lock.withLock { self.info = info }
    }

    func decode(_ packet: VideoPacket) {
        guard let info = lock.withLock({ self.info }) else { return }
        if lock.withLock({ waitingForKeyframe }) {
            guard packet.keyframe else {
                // The server paces itself by the frames it hears back about.
                onSkipped?(packet.frameId)
                return
            }
            lock.withLock { waitingForKeyframe = false }
        }
        let started = CACurrentMediaTime()
        let pair = PicturePair(expectsAux: packet.aux != nil)
        let done: (CVPixelBuffer?, CVPixelBuffer?) -> Void = { [weak self] main, aux in
            guard let self else { return }
            guard let main, packet.aux == nil || aux != nil else {
                self.lost(packet.frameId)
                return
            }
            let picture = Picture(main: main, aux: aux, info: info)
            self.onPicture?(packet.frameId, picture, CACurrentMediaTime() - started)
        }
        main.decode(packet.main, sets: packet.mainSets, pts: packet.ptsUs) { buffer in
            pair.set(main: buffer, then: done)
        }
        if let data = packet.aux {
            aux.decode(data, sets: packet.auxSets, pts: packet.ptsUs) { buffer in
                pair.set(aux: buffer, then: done)
            }
        }
    }

    private func lost(_ frame: UInt64) {
        let first = lock.withLock {
            defer { waitingForKeyframe = true }
            return !waitingForKeyframe
        }
        onSkipped?(frame)
        if first { onLost?() }
    }

    func invalidate() {
        main.invalidate()
        aux.invalidate()
    }
}

/// The two halves of a picture, which finish on their own.
private final class PicturePair {
    private let lock = NSLock()
    private var main: CVPixelBuffer?
    private var aux: CVPixelBuffer?
    private var left: Int

    init(expectsAux: Bool) {
        left = expectsAux ? 2 : 1
    }

    func set(
        main: CVPixelBuffer? = nil, aux: CVPixelBuffer? = nil,
        then done: (CVPixelBuffer?, CVPixelBuffer?) -> Void
    ) {
        let halves: (CVPixelBuffer?, CVPixelBuffer?)? = lock.withLock {
            if let main { self.main = main }
            if let aux { self.aux = aux }
            left -= 1
            return left == 0 ? (self.main, self.aux) : nil
        }
        if let halves { done(halves.0, halves.1) }
    }
}

/// One H.264 stream.
private final class StreamDecoder {
    private var sets: ParameterSets?
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    func decode(
        _ data: Data, sets: ParameterSets?, pts: UInt64,
        done: @escaping (CVPixelBuffer?) -> Void
    ) {
        if let sets, sets != self.sets || session == nil {
            open(sets)
        }
        guard let session, let sample = sample(data, pts: pts) else {
            done(nil)
            return
        }
        // Asynchronous, so the two streams decode side by side. Without
        // temporal processing the pictures come out one for one, in order.
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample,
            flags: [._EnableAsynchronousDecompression, ._1xRealTimePlayback], infoFlagsOut: nil
        ) { status, _, buffer, _, _ in
            done(status == noErr ? buffer : nil)
        }
        if status != noErr {
            // The app coming back from the background, for one, takes the
            // decoder away.
            invalidate()
            done(nil)
        }
    }

    func invalidate() {
        if let session {
            // Every frame has to be answered for, those in flight too.
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
    }

    private func open(_ sets: ParameterSets) {
        var format: CMVideoFormatDescription?
        sets.sps.withUnsafeBytes { sps in
            sets.pps.withUnsafeBytes { pps in
                let pointers = [
                    sps.bindMemory(to: UInt8.self).baseAddress!,
                    pps.bindMemory(to: UInt8.self).baseAddress!,
                ]
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2, parameterSetPointers: pointers,
                    parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format)
            }
        }
        guard let format else { return }
        self.sets = sets
        self.format = format
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: format) {
            return
        }
        invalidate()
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &session)
        if let session {
            VTSessionSetProperty(
                session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        }
    }

    private func sample(_ data: Data, pts: UInt64) -> CMSampleBuffer? {
        guard let format, !data.isEmpty else { return nil }
        var block: CMBlockBuffer?
        guard
            CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil,
                customBlockSource: nil, offsetToData: 0, dataLength: data.count,
                flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
            let block,
            data.withUnsafeBytes({
                CMBlockBufferReplaceDataBytes(
                    with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                    dataLength: data.count)
            }) == noErr
        else { return nil }
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: CMTime(value: CMTimeValue(pts), timescale: 1_000_000),
            decodeTimeStamp: .invalid)
        var size = data.count
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
            sampleSizeArray: &size, sampleBufferOut: &sample)
        return sample
    }
}
