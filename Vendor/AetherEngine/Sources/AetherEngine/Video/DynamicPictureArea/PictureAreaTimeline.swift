import CoreGraphics
import Foundation

/// What one decoded frame said about the picture area, on the item axis (`AVPlayerItem` seconds).
struct PictureAreaSample: Sendable, Equatable {
    let time: Double
    let evidence: PictureAreaEvidence
}

/// From `start` on, until the next segment or the end of its covered range, the picture is `area`.
struct PictureAreaSegment: Sendable, Equatable {
    let start: Double
    /// nil is the whole frame: nothing to crop.
    let area: CGRect?
    /// The cinema ratio the area is closest to, for a status line.
    let snappedRatio: Double?
}

/// Turns per-frame measurements into crop segments for the dynamic picture area (hard cuts).
///
/// The rules lean towards leaving a sliver of bar rather than cutting picture:
/// - A frame with picture outside the current area widens it from that frame on.
/// - A narrower area needs agreeing frames over `narrowingHold` that snap to a cinema ratio
///   (`unsnappedNarrowingHold` if they do not snap). It then applies from the first of them, which
///   is possible because the analyser runs ahead of playback.
/// - Black and too-dark frames neither widen nor confirm anything.
/// - Where nothing was measured, there is no crop.
///
/// Measurements are kept for the whole item, so a seek back finds its segments again.
struct PictureAreaTimeline: Sendable {
    static let narrowingHold: Double = 0.5
    static let unsnappedNarrowingHold: Double = 3.0
    static let minimumNarrowingSamples = 2
    /// Edges closer than this (frame units) are the same edge. About four rows of a 1080-row frame: the
    /// measurement's own wobble from compression noise.
    static let edgeTolerance: CGFloat = 0.004
    /// Covered ranges closer than this (seconds) join into one.
    static let joinGap: Double = 0.25

    let displayAspect: Double
    private(set) var samples: [PictureAreaSample] = []
    private(set) var covered: [ClosedRange<Double>] = []
    private(set) var plans: [Plan] = []

    struct Plan: Sendable, Equatable {
        let range: ClosedRange<Double>
        let segments: [PictureAreaSegment]
    }

    init(displayAspect: Double) {
        self.displayAspect = displayAspect > 0 ? displayAspect : 16.0 / 9.0
    }

    /// Adds what the analyser measured over `range` (one GOP, usually) and plans again. A frame
    /// measured twice (after a seek back) keeps its newest reading.
    mutating func add(_ new: [PictureAreaSample], covering range: ClosedRange<Double>) {
        if !new.isEmpty {
            var byTime: [Int64: PictureAreaSample] = [:]
            for s in samples { byTime[Self.key(s.time)] = s }
            for s in new { byTime[Self.key(s.time)] = s }
            samples = byTime.values.sorted { $0.time < $1.time }
        }
        covered = Self.join(covered + [range])
        plans = covered.map { range in
            Plan(range: range, segments: Self.segments(for: samples.filter { range.contains($0.time) },
                                                       from: range.lowerBound, displayAspect: displayAspect))
        }
    }

    /// Forgets everything (a new item).
    mutating func reset() {
        samples = []
        covered = []
        plans = []
    }

    /// The area to show for the frames from `from` to `to`: the widest any segment in that window asks
    /// for. nil (no crop) when part of the window was never measured.
    func area(from: Double, to: Double) -> CGRect? {
        let lo = min(from, to), hi = max(from, to)
        guard let plan = plans.first(where: { $0.range.contains(lo) && $0.range.contains(hi) }) else { return nil }
        var union: CGRect?
        var found = false
        for (i, segment) in plan.segments.enumerated() {
            let end = i + 1 < plan.segments.count ? plan.segments[i + 1].start : plan.range.upperBound
            guard segment.start <= hi, end >= lo else { continue }
            guard let area = segment.area else { return nil }
            union = union.map { $0.union(area) } ?? area
            found = true
        }
        return found ? union : nil
    }

    /// The segment in force at `time`, for a status line. nil when `time` was never measured.
    func segment(at time: Double) -> PictureAreaSegment? {
        guard let plan = plans.first(where: { $0.range.contains(time) }) else { return nil }
        return plan.segments.last { $0.start <= time }
    }

    /// How far measured time reaches past `time` without a gap, in seconds; 0 when `time` is not covered.
    func lead(after time: Double) -> Double {
        guard let range = covered.first(where: { $0.contains(time) }) else { return 0 }
        return range.upperBound - time
    }

    // MARK: - Planning

    static func segments(for samples: [PictureAreaSample], from start: Double,
                         displayAspect: Double) -> [PictureAreaSegment] {
        var segments = [PictureAreaSegment(start: start, area: nil, snappedRatio: nil)]
        var current: CGRect?          // nil: the whole frame
        var candidate: (start: Double, last: Double, union: CGRect, count: Int)?

        func set(_ area: CGRect?, ratio: Double?, at time: Double) {
            let area = area.flatMap { PictureArea(rect: $0).isFullFrame ? nil : $0 }
            current = area
            let segment = PictureAreaSegment(start: time, area: area, snappedRatio: area == nil ? nil : ratio)
            if let last = segments.last, last.start >= time - 0.000_5 {
                segments[segments.count - 1] = segment
            } else {
                segments.append(segment)
            }
        }

        for sample in samples {
            switch sample.evidence {
            case .black:
                continue
            case .lit(let rect):
                if !contains(current, rect) {
                    let wider = current.map { $0.union(rect) }
                    set(wider, ratio: ratio(of: wider, displayAspect: displayAspect), at: sample.time)
                    candidate = nil
                }
            case .defines(let reading):
                let rect = reading.rect
                if !contains(current, rect) {
                    let wider = current.map { $0.union(rect) }
                    set(wider, ratio: ratio(of: wider, displayAspect: displayAspect), at: sample.time)
                    candidate = nil
                    continue
                }
                if nearlyEqual(current ?? CGRect(x: 0, y: 0, width: 1, height: 1), rect) {
                    candidate = nil
                    continue
                }
                // Narrower than what is shown.
                if var c = candidate {
                    c.union = c.union.union(rect)
                    c.last = sample.time
                    c.count += 1
                    candidate = nearlyEqual(current ?? CGRect(x: 0, y: 0, width: 1, height: 1), c.union) ? nil : c
                } else {
                    candidate = (sample.time, sample.time, rect, 1)
                }
                if let c = candidate, c.count >= minimumNarrowingSamples {
                    let snapped = PictureAreaDetector.snapped(c.union, displayAspect: displayAspect)
                    let hold = snapped.snappedRatio == nil ? unsnappedNarrowingHold : narrowingHold
                    if c.last - c.start >= hold {
                        // Never inside what was measured: a snap may widen the area, never shrink it.
                        set(snapped.rect.union(c.union), ratio: snapped.snappedRatio, at: c.start)
                        candidate = nil
                    }
                }
            }
        }
        return segments
    }

    static func contains(_ outer: CGRect?, _ inner: CGRect) -> Bool {
        guard let outer else { return true }
        return outer.insetBy(dx: -edgeTolerance, dy: -edgeTolerance).contains(inner)
    }

    static func nearlyEqual(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= edgeTolerance && abs(a.maxX - b.maxX) <= edgeTolerance
            && abs(a.minY - b.minY) <= edgeTolerance && abs(a.maxY - b.maxY) <= edgeTolerance
    }

    private static func ratio(of area: CGRect?, displayAspect: Double) -> Double? {
        guard let area else { return nil }
        let snapped = PictureAreaDetector.snapped(area, displayAspect: displayAspect)
        guard let ratio = snapped.snappedRatio, nearlyEqual(snapped.rect, area) else { return nil }
        return ratio
    }

    private static func key(_ time: Double) -> Int64 { Int64((time * 1000).rounded()) }

    static func join(_ ranges: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
        var out: [ClosedRange<Double>] = []
        for r in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = out.last, r.lowerBound <= last.upperBound + joinGap {
                out[out.count - 1] = last.lowerBound...max(last.upperBound, r.upperBound)
            } else {
                out.append(r)
            }
        }
        return out
    }
}
