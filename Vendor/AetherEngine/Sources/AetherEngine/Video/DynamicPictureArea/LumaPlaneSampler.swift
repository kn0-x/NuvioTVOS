import CoreVideo
import Foundation

/// Reads a decoded frame's luma plane into the grey copy `PictureAreaDetector` measures, without drawing
/// an image first.
///
/// Rows matter more than columns here: the rows give the top and bottom edges of a letterbox, which is
/// where a crop change shows. So the copy keeps up to `maxHeight` rows (1080: one row of a 1080p frame)
/// and only `maxWidth` columns.
enum LumaPlaneSampler {
    static let maxWidth = 240
    static let maxHeight = 1080

    /// The pixel formats `HardwareVideoDecoder` hands out for a luma plane: 8- and 10-bit 4:2:0. Its one
    /// 10-bit full-range output is a Dolby Vision Profile 5 picture, whose first plane is IPT's I, not
    /// luma, so that format is left out and such a source is not measured.
    static func isSupported(_ format: OSType) -> Bool {
        layout(of: format) != nil
    }

    private struct Layout {
        let bytesPerSample: Int
        let fullRange: Bool
    }

    private static func layout(of format: OSType) -> Layout? {
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            return Layout(bytesPerSample: 1, fullRange: false)
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            return Layout(bytesPerSample: 1, fullRange: true)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
            return Layout(bytesPerSample: 2, fullRange: false)
        default:
            return nil
        }
    }

    static func grayFrame(from buffer: CVPixelBuffer) -> GrayFrame? {
        guard let layout = layout(of: CVPixelBufferGetPixelFormatType(buffer)) else { return nil }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        return grayFrame(base: UnsafeRawPointer(base), width: width, height: height, bytesPerRow: stride,
                         bytesPerSample: layout.bytesPerSample, fullRange: layout.fullRange)
    }

    /// The sampling itself, apart from CoreVideo so tests can feed it a plane.
    ///
    /// Two-byte samples hold the 10-bit value in their top bits (`x420`), so the high byte is the 8-bit
    /// value. Video range (16 to 235) is stretched to full range, so the detector's thresholds mean the
    /// same as on a drawn image.
    static func grayFrame(base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int,
                          bytesPerSample: Int, fullRange: Bool) -> GrayFrame? {
        guard width > 0, height > 0, bytesPerSample == 1 || bytesPerSample == 2,
              bytesPerRow >= width * bytesPerSample else { return nil }
        let w = min(width, maxWidth)
        let h = min(height, maxHeight)
        var map = [UInt8](repeating: 0, count: 256)
        for v in 0..<256 {
            map[v] = fullRange ? UInt8(v) : UInt8(max(0, min(255, ((v - 16) * 255 + 109) / 219)))
        }
        var pixels = [UInt8](repeating: 0, count: w * h)
        // Each output column and row takes the source sample at its centre.
        let columns = (0..<w).map { min(width - 1, ($0 * width + width / 2) / w) }
        let highByte = bytesPerSample == 2 ? 1 : 0   // little-endian: the high byte comes second
        pixels.withUnsafeMutableBufferPointer { out in
            for y in 0..<h {
                let sourceRow = min(height - 1, (y * height + height / 2) / h)
                let row = base.advanced(by: sourceRow * bytesPerRow)
                let outRow = y * w
                for x in 0..<w {
                    let value = row.load(fromByteOffset: columns[x] * bytesPerSample + highByte, as: UInt8.self)
                    out[outRow + x] = map[Int(value)]
                }
            }
        }
        return GrayFrame(width: w, height: h, pixels: pixels)
    }
}
