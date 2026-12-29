// The dynamic picture area's timeline: hard cuts between plateaus, leaning towards bars.
import CoreGraphics
import Testing
@testable import AetherEngine

@Suite("Dynamic picture area timeline: cuts land on the right frame and never cut picture", .timeLimit(.minutes(1)))
struct DynamicPictureAreaTimelineTests {

    static let frameAspect = 16.0 / 9.0
    static let full = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// A 2.39 picture in a 16:9 frame.
    static let scope: CGRect = {
        let h = (16.0 / 9.0) / 2.39
        return CGRect(x: 0, y: (1 - h) / 2, width: 1, height: h)
    }()

    static func samples(_ rect: CGRect, from start: Double, to end: Double, fps: Double = 24) -> [PictureAreaSample] {
        stride(from: start, to: end, by: 1 / fps).map {
            PictureAreaSample(time: $0, evidence: .defines(PictureAreaReading(rect: rect)))
        }
    }

    static func timeline(_ samples: [PictureAreaSample], covering range: ClosedRange<Double>) -> PictureAreaTimeline {
        var t = PictureAreaTimeline(displayAspect: frameAspect)
        t.add(samples, covering: range)
        return t
    }

    @Test("A 16:9 shot cut to 2.39 switches at the first 2.39 frame")
    func hardCutNarrows() {
        let t = Self.timeline(Self.samples(Self.full, from: 0, to: 10) + Self.samples(Self.scope, from: 10, to: 20),
                              covering: 0...20)
        #expect(t.segment(at: 9.99)?.area == nil)
        let at = t.segment(at: 10.0)
        #expect(at?.area != nil)
        #expect(at?.snappedRatio == 2.39)
        #expect(at?.area.map { $0.contains(Self.scope) } == true)
    }

    @Test("A 2.39 shot cut to 16:9 widens at the first 16:9 frame")
    func hardCutWidens() {
        let t = Self.timeline(Self.samples(Self.scope, from: 0, to: 10) + Self.samples(Self.full, from: 10, to: 20),
                              covering: 0...20)
        #expect(t.segment(at: 9.9)?.area != nil)
        #expect(t.segment(at: 10.0)?.area == nil)
    }

    @Test("A narrowing shorter than the hold is ignored")
    func shortNarrowingIgnored() {
        let t = Self.timeline(Self.samples(Self.full, from: 0, to: 5) + Self.samples(Self.scope, from: 5, to: 5.3)
                              + Self.samples(Self.full, from: 5.3, to: 10), covering: 0...10)
        #expect(t.segment(at: 5.1)?.area == nil)
    }

    @Test("Dark frames hold the crop; a lit frame outside it widens at once")
    func darkHoldsLitWidens() {
        var samples = Self.samples(Self.scope, from: 0, to: 5)
        samples += stride(from: 5.0, to: 6.0, by: 1 / 24.0).map { PictureAreaSample(time: $0, evidence: .black) }
        samples.append(PictureAreaSample(time: 6.0, evidence: .lit(CGRect(x: 0.4, y: 0.02, width: 0.2, height: 0.1))))
        let t = Self.timeline(samples, covering: 0...7)
        #expect(t.segment(at: 5.5)?.area != nil)
        let after = t.segment(at: 6.0)?.area
        #expect(after.map { $0.minY <= 0.02 + PictureAreaTimeline.edgeTolerance } == true)
    }

    @Test("A darker frame inside the crop never narrows it below a snapped ratio")
    func darkEdgesDoNotNarrow() {
        // A dim stretch whose measured top and bottom creep in by 10 rows of 1080, for 2 s.
        let dim = Self.scope.insetBy(dx: 0, dy: 10.0 / 1080)
        let t = Self.timeline(Self.samples(Self.scope, from: 0, to: 4) + Self.samples(dim, from: 4, to: 6)
                              + Self.samples(Self.scope, from: 6, to: 10), covering: 0...10)
        let shown = t.segment(at: 5)?.area
        #expect(shown.map { $0.contains(Self.scope.insetBy(dx: 0, dy: 0.001)) } == true)
    }

    @Test("Keyframes alone are enough to settle a plateau, applied from its first keyframe")
    func sparseSamples() {
        let keys = stride(from: 0.0, to: 20.0, by: 2.0).map {
            PictureAreaSample(time: $0, evidence: .defines(PictureAreaReading(rect: $0 < 10 ? Self.full : Self.scope)))
        }
        let t = Self.timeline(keys, covering: 0...20)
        #expect(t.segment(at: 9)?.area == nil)
        #expect(t.segment(at: 10)?.snappedRatio == 2.39)
    }

    @Test("Where nothing was measured there is no crop, and the window takes the widest area")
    func coverageAndWindow() {
        let t = Self.timeline(Self.samples(Self.scope, from: 0, to: 5) + Self.samples(Self.full, from: 5, to: 10),
                              covering: 0...10)
        #expect(t.area(from: 11, to: 11.1) == nil)
        #expect(t.area(from: 2, to: 2.1) != nil)
        // The window reaches the 16:9 shot: whole frame, before the cut lands.
        #expect(t.area(from: 4.9, to: 5.05) == nil)
        #expect(t.lead(after: 4) == 6)
    }

    @Test("A seek back keeps what was measured; newer readings replace older ones")
    func seekBackReuses() {
        var t = PictureAreaTimeline(displayAspect: Self.frameAspect)
        t.add(Self.samples(Self.scope, from: 0, to: 10), covering: 0...10)
        t.add(Self.samples(Self.scope, from: 30, to: 40), covering: 30...40)
        #expect(t.segment(at: 5)?.snappedRatio == 2.39)
        #expect(t.segment(at: 20) == nil)
        t.add(Self.samples(Self.full, from: 0, to: 10), covering: 0...10)
        #expect(t.segment(at: 5)?.area == nil)
    }

    @Test("Neighbouring keyframes that disagree ask for the whole GOP")
    func keyframeDisagreement() {
        let full = PictureAreaEvidence.defines(PictureAreaReading(rect: Self.full))
        let scope = PictureAreaEvidence.defines(PictureAreaReading(rect: Self.scope))
        #expect(!PictureAreaAnalyser.disagree(scope, scope))
        #expect(PictureAreaAnalyser.disagree(full, scope))
        #expect(PictureAreaAnalyser.disagree(.black, scope))
        #expect(!PictureAreaAnalyser.disagree(.black, .black))
        #expect(!PictureAreaAnalyser.disagree(scope, .lit(Self.scope.insetBy(dx: 0.1, dy: 0.05))))
        #expect(PictureAreaAnalyser.disagree(scope, .lit(Self.full)))
    }
}

@Suite("Luma plane sampling for the dynamic picture area", .timeLimit(.minutes(1)))
struct LumaPlaneSamplerTests {

    /// A 10-bit video-range plane (x420): black bars of `bar` rows top and bottom, grey picture between.
    static func plane(width: Int, height: Int, bar: Int) -> [UInt16] {
        var p = [UInt16](repeating: 64 << 6, count: width * height)
        for y in bar..<(height - bar) {
            for x in 0..<width { p[y * width + x] = 512 << 6 }
        }
        return p
    }

    @Test("A 2.39 picture in a 3840x2160 10-bit plane measures its bars to a row of 1080")
    func tenBitLetterbox() throws {
        let width = 3840, height = 2160, bar = 276   // 2160 rows, 2.39 picture: 276 rows each side
        let p = Self.plane(width: width, height: height, bar: bar)
        let frame = try #require(p.withUnsafeBytes {
            LumaPlaneSampler.grayFrame(base: $0.baseAddress!, width: width, height: height,
                                       bytesPerRow: width * 2, bytesPerSample: 2, fullRange: false)
        })
        #expect(frame.width == LumaPlaneSampler.maxWidth)
        #expect(frame.height == LumaPlaneSampler.maxHeight)
        guard case .defines(let reading) = PictureAreaDetector.evidence(of: frame) else {
            Issue.record("expected a defining reading")
            return
        }
        #expect(abs(reading.rect.minY - Double(bar) / Double(height)) <= 1.0 / 1080)
        #expect(abs(reading.rect.maxY - Double(height - bar) / Double(height)) <= 1.0 / 1080)
    }

    @Test("Video-range black reads as black")
    func videoRangeBlack() throws {
        let p = [UInt8](repeating: 16, count: 64 * 36)
        let frame = try #require(p.withUnsafeBytes {
            LumaPlaneSampler.grayFrame(base: $0.baseAddress!, width: 64, height: 36,
                                       bytesPerRow: 64, bytesPerSample: 1, fullRange: false)
        })
        #expect(PictureAreaDetector.evidence(of: frame) == .black)
    }
}
