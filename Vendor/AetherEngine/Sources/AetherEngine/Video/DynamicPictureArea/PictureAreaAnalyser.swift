import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import CoreMedia
import CoreVideo
import Foundation

/// Measures where the picture sits in the frames the segment producer writes, ahead of playback, for the
/// dynamic picture area.
///
/// The producer hands over a copy of each video packet once it is written to the served stream, with
/// the item time it plays at. The analyser keeps one GOP at a time on a low-priority queue:
/// - Each keyframe is decoded on its own, on a second `HardwareVideoDecoder`, and measured.
/// - When a GOP's two keyframes disagree, the whole GOP is decoded and every frame measured, so the
///   timeline learns the frame where the bars change.
/// - When they agree, the frames between them are taken to agree too. A change that starts and ends
///   inside one GOP is missed.
///
/// Nothing here blocks the producer: a copy is made on its thread and everything else runs on the queue.
/// When the queue falls behind by `maxQueuedBytes`, packets other than keyframes are dropped and the GOPs
/// they belonged to are measured at their keyframes only.
final class PictureAreaAnalyser: @unchecked Sendable {

    struct Status: Sendable, Equatable {
        var keyframesDecoded = 0
        var gopsFullyDecoded = 0
        /// GOPs whose keyframes disagreed but whose frames were not all there (dropped or too many).
        var gopsMeasuredAtKeyframesOnly = 0
        var droppedPackets = 0
        /// Why nothing is measured, when nothing can be.
        var unsupported: String?
        /// Wall time of the last whole-GOP decode, milliseconds.
        var lastGOPDecodeMilliseconds: Double = 0
    }

    static let maxQueuedBytes = 96 << 20
    static let maxGOPPackets = 600
    static let maxGOPBytes = 128 << 20

    private let queue = DispatchQueue(label: "AetherEngine.PictureAreaAnalyser", qos: .utility)
    private let onUpdate: @Sendable (PictureAreaTimeline, Status) -> Void

    // Producer side, under `lock`.
    private let lock = NSLock()
    private var queuedBytes = 0
    private var droppedSinceLastUnit = false
    private var droppedPackets = 0
    private var stopped = false

    // Queue only.
    private var timeline: PictureAreaTimeline
    private var status = Status()
    private var formatContext: UnsafeMutablePointer<AVFormatContext>?
    private var stream: UnsafeMutablePointer<AVStream>?
    private var timeBase = AVRational(num: 0, den: 1)
    private var decoder: HardwareVideoDecoder?
    private var decoderFailed = false
    private var decoderOpenedOnce = false
    private var epoch: UInt64?
    private var gop: [Unit] = []
    private var gopBytes = 0
    private var gopIncomplete = false
    private var gopKeyEvidence: PictureAreaEvidence?
    private let collector = Collector()

    private struct Unit {
        let packet: UnsafeMutablePointer<AVPacket>
        let time: Double
        let sourceKey: Int64
        let isKeyframe: Bool
        let epoch: UInt64
        let gapBefore: Bool
        let size: Int
    }

    init(displayAspect: Double, onUpdate: @escaping @Sendable (PictureAreaTimeline, Status) -> Void) {
        self.timeline = PictureAreaTimeline(displayAspect: displayAspect)
        self.onUpdate = onUpdate
    }

    deinit {
        discardGOP()
        closeDecoder()
    }

    // MARK: - Producer side

    /// A producer generation began. `codecpar` is valid for the call only, so it is copied here.
    func begin(codecpar: UnsafePointer<AVCodecParameters>, timeBase: AVRational, epoch: UInt64) {
        guard let copy = avcodec_parameters_alloc() else { return }
        guard avcodec_parameters_copy(copy, codecpar) >= 0 else {
            var c: UnsafeMutablePointer<AVCodecParameters>? = copy
            avcodec_parameters_free(&c)
            return
        }
        let parameters = AnalyserBox((copy, timeBase))
        queue.async { [self] in
            var c: UnsafeMutablePointer<AVCodecParameters>? = parameters.value.0
            defer { avcodec_parameters_free(&c) }
            prepareStream(codecpar: parameters.value.0, timeBase: parameters.value.1)
        }
    }

    /// A deep copy of `packet` as it is about to be written, or nil. Handed back with `receive` once the
    /// write said when the stream shows it, or freed with `discard`.
    func copy(_ packet: UnsafePointer<AVPacket>) -> UnsafeMutablePointer<AVPacket>? {
        guard packet.pointee.pts != Int64.min, let data = packet.pointee.data, packet.pointee.size > 0 else { return nil }
        guard let copy = trackedPacketAlloc() else { return nil }
        guard av_new_packet(copy, packet.pointee.size) >= 0, let target = copy.pointee.data else {
            var failed: UnsafeMutablePointer<AVPacket>? = copy
            trackedPacketFree(&failed)
            return nil
        }
        memcpy(target, data, Int(packet.pointee.size))
        copy.pointee.pts = packet.pointee.pts
        copy.pointee.dts = packet.pointee.dts
        copy.pointee.duration = packet.pointee.duration
        copy.pointee.flags = packet.pointee.flags
        return copy
    }

    func discard(_ copy: UnsafeMutablePointer<AVPacket>) {
        var c: UnsafeMutablePointer<AVPacket>? = copy
        trackedPacketFree(&c)
    }

    /// The copy was written to the stream at `item`. Takes ownership of it.
    func receive(_ copy: UnsafeMutablePointer<AVPacket>, item: CMTime, sourceTimeBase: AVRational,
                 epoch: UInt64, isKeyframe: Bool) {
        let size = Int(copy.pointee.size)
        lock.lock()
        if stopped || (!isKeyframe && queuedBytes + size > Self.maxQueuedBytes) {
            if !stopped {
                droppedSinceLastUnit = true
                droppedPackets += 1
            }
            lock.unlock()
            discard(copy)
            return
        }
        queuedBytes += size
        let gapBefore = droppedSinceLastUnit
        droppedSinceLastUnit = false
        lock.unlock()

        let unit = Unit(packet: copy, time: item.seconds,
                        sourceKey: Self.key(ticks: copy.pointee.pts, timeBase: sourceTimeBase),
                        isKeyframe: isKeyframe, epoch: epoch, gapBefore: gapBefore, size: size)
        let box = AnalyserBox(unit)
        queue.async { [self] in process(box.value) }
    }

    /// Stops measuring and frees everything, on the queue.
    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        queue.async { [self] in
            discardGOP()
            closeDecoder()
        }
    }

    // MARK: - Queue

    private func process(_ unit: Unit) {
        lock.lock()
        queuedBytes -= unit.size
        let isStopped = stopped
        let dropped = droppedPackets
        lock.unlock()
        status.droppedPackets = dropped
        guard !isStopped else { discard(unit.packet); return }

        if unit.epoch != epoch {
            // A new producer (a seek, a restart): the open GOP's end is never coming.
            discardGOP()
            epoch = unit.epoch
        }
        if unit.gapBefore { gopIncomplete = true }

        guard unit.isKeyframe else {
            if gop.isEmpty {
                discard(unit.packet)   // before the first keyframe
            } else if gop.count >= Self.maxGOPPackets || gopBytes + unit.size > Self.maxGOPBytes {
                gopIncomplete = true
                discard(unit.packet)
            } else {
                gop.append(unit)
                gopBytes += unit.size
            }
            return
        }

        let keyEvidence = decodeAlone(unit)
        if !gop.isEmpty { closeGOP(nextKey: unit, nextEvidence: keyEvidence) }
        discardGOP()
        gop = [unit]
        gopBytes = unit.size
        gopKeyEvidence = keyEvidence
        gopIncomplete = false
        if let keyEvidence {
            timeline.add([PictureAreaSample(time: unit.time, evidence: keyEvidence)], covering: unit.time...unit.time)
        }
        onUpdate(timeline, status)
    }

    private func closeGOP(nextKey: Unit, nextEvidence: PictureAreaEvidence?) {
        guard let first = gop.first else { return }
        let start = first.time
        let end = max(start, nextKey.time)
        var samples: [PictureAreaSample] = []
        if let e = gopKeyEvidence { samples.append(PictureAreaSample(time: start, evidence: e)) }
        if let e = nextEvidence { samples.append(PictureAreaSample(time: end, evidence: e)) }
        if gop.count > 1, Self.disagree(gopKeyEvidence, nextEvidence) {
            if gopIncomplete {
                status.gopsMeasuredAtKeyframesOnly += 1
            } else {
                let began = DispatchTime.now().uptimeNanoseconds
                samples += decodeAll(gop)
                status.lastGOPDecodeMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - began) / 1_000_000
                status.gopsFullyDecoded += 1
            }
        }
        timeline.add(samples, covering: start...end)
    }

    /// Whether the frames between two keyframes may differ from them. A keyframe that could not be
    /// measured agrees with nothing.
    static func disagree(_ a: PictureAreaEvidence?, _ b: PictureAreaEvidence?) -> Bool {
        guard let a, let b else { return a != nil || b != nil }
        switch (a, b) {
        case (.black, .black):
            return false
        case (.defines(let x), .defines(let y)):
            return !PictureAreaTimeline.nearlyEqual(x.rect, y.rect)
        case (.lit(let x), .lit(let y)):
            return !PictureAreaTimeline.nearlyEqual(x, y)
        case (.defines(let x), .lit(let y)):
            return !PictureAreaTimeline.contains(x.rect, y)
        case (.lit(let x), .defines(let y)):
            return !PictureAreaTimeline.contains(y.rect, x)
        default:
            // One black, the other not: a fade in or out, and the first lit frame matters.
            return true
        }
    }

    // MARK: - Decoding

    private func prepareStream(codecpar: UnsafeMutablePointer<AVCodecParameters>, timeBase: AVRational) {
        if let stream, let existing = stream.pointee.codecpar,
           existing.pointee.codec_id == codecpar.pointee.codec_id,
           existing.pointee.width == codecpar.pointee.width,
           existing.pointee.height == codecpar.pointee.height,
           self.timeBase.num == timeBase.num, self.timeBase.den == timeBase.den {
            return   // the same track again: keep the decoder
        }
        closeDecoder()
        guard let context = avformat_alloc_context() else { return }
        guard let newStream = avformat_new_stream(context, nil), let target = newStream.pointee.codecpar,
              avcodec_parameters_copy(target, codecpar) >= 0 else {
            avformat_free_context(context)
            return
        }
        newStream.pointee.time_base = timeBase
        formatContext = context
        stream = newStream
        self.timeBase = timeBase
        decoderFailed = false
    }

    private func openDecoderIfNeeded() -> HardwareVideoDecoder? {
        if let decoder { return decoder }
        guard !decoderFailed, let stream else { return nil }
        let decoder = HardwareVideoDecoder()
        decoder.appliesOutputMetadata = false
        decoder.logsOpen = !decoderOpenedOnce
        let collector = self.collector
        do {
            try decoder.open(stream: stream) { buffer, time, _ in collector.put(buffer, at: time) }
        } catch {
            decoderFailed = true
            status.unsupported = "decoder did not open (\(error))"
            EngineLog.emit("[PictureAreaAnalyser] the measuring decoder did not open: \(error); "
                           + "the dynamic picture area stays uncropped", category: .session)
            return nil
        }
        if !decoderOpenedOnce {
            EngineLog.emit("[PictureAreaAnalyser] measuring decoder open", category: .session)
        }
        decoderOpenedOnce = true
        self.decoder = decoder
        return decoder
    }

    private func decodeAlone(_ unit: Unit) -> PictureAreaEvidence? {
        guard let decoder = openDecoderIfNeeded() else { return nil }
        collector.reset()
        feed(unit, to: decoder)
        drain(decoder)
        status.keyframesDecoded += 1
        let results = collector.take()
        noteUnsupported()
        return results[unit.sourceKey] ?? nil
    }

    private func decodeAll(_ units: [Unit]) -> [PictureAreaSample] {
        guard let decoder = openDecoderIfNeeded() else { return [] }
        collector.reset()
        for unit in units { feed(unit, to: decoder) }
        drain(decoder)
        let results = collector.take()
        noteUnsupported()
        var samples: [PictureAreaSample] = []
        for unit in units {
            if let evidence = results[unit.sourceKey] ?? nil {
                samples.append(PictureAreaSample(time: unit.time, evidence: evidence))
            }
        }
        return samples
    }

    private func feed(_ unit: Unit, to decoder: HardwareVideoDecoder) {
        guard let clone = av_packet_clone(unit.packet) else { return }
        var owned: UnsafeMutablePointer<AVPacket>? = clone
        defer { av_packet_free(&owned) }
        decoder.decode(packet: clone)
    }

    /// Waits for every frame fed so far. Twice: the first flush asks for the delayed frames, the second
    /// waits for them to arrive.
    private func drain(_ decoder: HardwareVideoDecoder) {
        decoder.flush()
        decoder.flush()
    }

    private func noteUnsupported() {
        if collector.sawUnsupportedFormat, status.unsupported == nil {
            status.unsupported = "frames have no luma plane to measure (Dolby Vision Profile 5)"
            EngineLog.emit("[PictureAreaAnalyser] decoded frames have no luma plane to measure; "
                           + "the dynamic picture area stays uncropped", category: .session)
        }
    }

    private func closeDecoder() {
        decoder?.close()
        decoder = nil
        if let context = formatContext {
            avformat_free_context(context)
        }
        formatContext = nil
        stream = nil
    }

    private func discardGOP() {
        for unit in gop { discard(unit.packet) }
        gop = []
        gopBytes = 0
        gopKeyEvidence = nil
        gopIncomplete = false
    }

    // MARK: - Keys

    /// A frame's time in microseconds, the same number from a packet's ticks and from the time the
    /// decoder reports for its frame.
    static func key(ticks: Int64, timeBase: AVRational) -> Int64 {
        guard timeBase.den > 0 else { return Int64.min }
        return Int64((Double(ticks) * Double(timeBase.num) / Double(timeBase.den) * 1_000_000).rounded())
    }

    static func key(_ time: CMTime) -> Int64 {
        Int64((time.seconds * 1_000_000).rounded())
    }

    /// Measures decoded frames as they arrive, on the decoder's thread.
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var results: [Int64: PictureAreaEvidence?] = [:]
        private(set) var sawUnsupportedFormat = false

        func put(_ buffer: CVPixelBuffer, at time: CMTime) {
            let evidence: PictureAreaEvidence?
            if LumaPlaneSampler.isSupported(CVPixelBufferGetPixelFormatType(buffer)) {
                evidence = LumaPlaneSampler.grayFrame(from: buffer).flatMap { PictureAreaDetector.evidence(of: $0) }
            } else {
                evidence = nil
                lock.lock(); sawUnsupportedFormat = true; lock.unlock()
            }
            lock.lock()
            results[PictureAreaAnalyser.key(time)] = evidence
            lock.unlock()
        }

        func reset() {
            lock.lock(); results.removeAll(); lock.unlock()
        }

        func take() -> [Int64: PictureAreaEvidence?] {
            lock.lock(); defer { results.removeAll(); lock.unlock() }
            return results
        }
    }
}

/// Carries a value the compiler cannot prove Sendable across a queue hop whose ordering makes it safe.
private struct AnalyserBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
