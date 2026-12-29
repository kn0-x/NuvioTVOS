import AVFoundation
import CoreGraphics
import Foundation
import QuartzCore

/// What the dynamic picture area is doing, for a status line or a diagnostics screen.
public struct DynamicPictureAreaReport: Sendable, Equatable {
    public init() {}

    public var isEnabled = false
    /// Why nothing is measured on this load (a live stream, the software path, Dolby Vision Profile 5).
    public var unavailableReason: String?
    /// The area shown now, normalized to the frame; nil for the whole frame.
    public var area: CGRect?
    /// The cinema ratio of the area shown now, when it is one.
    public var snappedRatio: Double?
    /// How far past the playhead the measurements reach, seconds.
    public var leadSeconds: Double = 0
    public var keyframesDecoded = 0
    public var gopsFullyDecoded = 0
    public var gopsMeasuredAtKeyframesOnly = 0
    public var droppedPackets = 0
    public var lastGOPDecodeMilliseconds: Double = 0
}

extension AetherEngine {

    /// Turns the dynamic picture area on or off. While on, the engine follows the bars painted into the
    /// frame shot by shot and sets `fillPictureArea` itself, switching at the frame where the bars change
    /// (hard cuts). It measures frames ahead of playback on a second decoder, so the host draws nothing
    /// and runs no scanner.
    ///
    /// - It stays on across loads until turned off.
    /// - Native route, VOD only. Elsewhere `dynamicPictureAreaReport.unavailableReason` says why, and
    ///   the picture is left uncropped.
    /// - Turned on mid-film, it starts where the producer is reading, up to about 100 s ahead; until then
    ///   the picture is uncropped. After a seek it starts at the seek point.
    /// - Turning it off clears the fill area.
    public func setDynamicPictureArea(_ enabled: Bool, scaling: PictureScaling = .fit) {
        let controller = dynamicPictureArea
        guard enabled != controller.isEnabled || scaling != controller.scaling else { return }
        controller.scaling = scaling
        if !enabled {
            controller.isEnabled = false
            stopDynamicPictureArea()
            setFillPictureArea(nil, animated: false)
            return
        }
        let wasEnabled = controller.isEnabled
        controller.isEnabled = true
        guard !wasEnabled else { return }
        if let session = nativeVideoSession {
            prepareDynamicPictureArea(session: session)
            if let player = nativeHost?.avPlayer { startDynamicPictureArea(player: player) }
        }
    }

    public var isDynamicPictureAreaEnabled: Bool { dynamicPictureArea.isEnabled }

    public var dynamicPictureAreaReport: DynamicPictureAreaReport {
        dynamicPictureArea.report(nativeRoute: nativeVideoSession != nil)
    }

    /// Builds the analyser for the session `loadNative` is about to start, so the first producer feeds it.
    func prepareDynamicPictureArea(session: HLSVideoEngine) {
        let controller = dynamicPictureArea
        controller.stopAnalyser()
        guard controller.isEnabled else { return }
        guard !loadedOptions.isLive else {
            controller.unavailableReason = "live stream"
            return
        }
        controller.unavailableReason = nil
        let presented = CGSize(width: Double(sourceVideoWidth) * sourceVideoPixelAspectRatio,
                               height: Double(sourceVideoHeight))
        let aspect = presented.width > 1 && presented.height > 1 ? presented.width / presented.height : 16.0 / 9.0
        let generation = controller.beginGeneration()
        let analyser = PictureAreaAnalyser(displayAspect: aspect) { [weak controller] timeline, status in
            guard let controller else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    controller.update(timeline, status: status, generation: generation)
                }
            }
        }
        controller.analyser = analyser
        controller.session = session
        session.setPictureAreaAnalyser(analyser)
        EngineLog.emit("[DynamicPictureArea] measuring ahead of playback (frame aspect "
                       + String(format: "%.3f", aspect) + ")", category: .engine)
    }

    /// Starts following the player once the native host exists.
    func startDynamicPictureArea(player: AVPlayer) {
        let controller = dynamicPictureArea
        guard controller.isEnabled, controller.analyser != nil else { return }
        controller.start(engine: self, player: player)
    }

    func stopDynamicPictureArea() {
        dynamicPictureArea.stopAnalyser()
    }
}

/// The state behind `setDynamicPictureArea`: the analyser of the current load, the timeline it built,
/// and the display link that applies it.
@MainActor
final class DynamicPictureAreaController: NSObject {
    /// The window around the playhead whose widest area is shown: a frame behind to three ahead (at
    /// 24 fps), so a widening lands a little early and a narrowing a little late.
    static let lookBehind = 0.042
    static let lookAhead = 0.125

    var isEnabled = false
    var scaling: PictureScaling = .fit
    var unavailableReason: String?
    var analyser: PictureAreaAnalyser?
    weak var session: HLSVideoEngine?
    private(set) var timeline: PictureAreaTimeline?
    private var status = PictureAreaAnalyser.Status()
    private weak var engine: AetherEngine?
    private weak var player: AVPlayer?
    #if canImport(UIKit)
    private var displayLink: CADisplayLink?
    #else
    private var timer: Timer?
    #endif

    /// Bumped for every analyser, so a late update from the previous load is dropped.
    private var generation = 0

    func beginGeneration() -> Int {
        generation += 1
        return generation
    }

    func update(_ timeline: PictureAreaTimeline, status: PictureAreaAnalyser.Status, generation: Int) {
        guard analyser != nil, generation == self.generation else { return }
        self.timeline = timeline
        self.status = status
    }

    func start(engine: AetherEngine, player: AVPlayer) {
        self.engine = engine
        self.player = player
        #if canImport(UIKit)
        if displayLink == nil {
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        #else
        if timer == nil {
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
        #endif
    }

    func stopAnalyser() {
        #if canImport(UIKit)
        displayLink?.invalidate()
        displayLink = nil
        #else
        timer?.invalidate()
        timer = nil
        #endif
        session?.setPictureAreaAnalyser(nil)
        session = nil
        analyser?.stop()
        analyser = nil
        timeline = nil
        status = PictureAreaAnalyser.Status()
        player = nil
    }

    @objc private func tick() {
        guard isEnabled, let engine, let player else { return }
        let time = player.currentTime().seconds
        guard time.isFinite else { return }
        let target = timeline?.area(from: time - Self.lookBehind, to: time + Self.lookAhead)
        let current = engine.fillPictureArea
        if target != current || (target != nil && engine.fillPictureScaling != scaling) {
            engine.setFillPictureArea(target, scaling: scaling, animated: false)
        }
    }

    func report(nativeRoute: Bool) -> DynamicPictureAreaReport {
        var report = DynamicPictureAreaReport()
        report.isEnabled = isEnabled
        guard isEnabled else { return report }
        report.unavailableReason = unavailableReason ?? status.unsupported
            ?? (analyser == nil && !nativeRoute ? "not on this playback path" : nil)
        if let time = player?.currentTime().seconds, time.isFinite, let timeline {
            let segment = timeline.segment(at: time)
            report.area = segment?.area
            report.snappedRatio = segment?.snappedRatio
            report.leadSeconds = timeline.lead(after: time)
        }
        report.keyframesDecoded = status.keyframesDecoded
        report.gopsFullyDecoded = status.gopsFullyDecoded
        report.gopsMeasuredAtKeyframesOnly = status.gopsMeasuredAtKeyframesOnly
        report.droppedPackets = status.droppedPackets
        report.lastGOPDecodeMilliseconds = status.lastGOPDecodeMilliseconds
        return report
    }
}
