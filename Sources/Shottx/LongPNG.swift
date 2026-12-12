import CoreGraphics
import Foundation
import zlib

/// ImageIO can write a 400,000-row PNG but rejects it on read on some versions
/// of macOS. This fallback handles the noninterlaced 8-bit RGB(A) files produced
/// by the screenshot pipeline. Ordinary images always use ImageIO.
enum LongPNG {
    static func decode(_ data: Data) -> CGImage? {
        guard data.count <= HistoryLimits.pngBytes,
            data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]), data.count >= 45
        else { return nil }
        return data.withUnsafeBytes { raw in
            func word(_ offset: Int) -> UInt32 {
                raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian
            }
            let width = Int(word(16)), height = Int(word(20))
            guard word(8) == 13, word(12) == 0x49484452, max(width, height) > 65_000,
                Raster.fits(width, height), raw[24] == 8, raw[25] == 6 || raw[25] == 2,
                raw[26] == 0, raw[27] == 0, raw[28] == 0
            else { return nil }
            let channels = raw[25] == 6 ? 4 : 3
            let bytes = raw.bindMemory(to: UInt8.self)
            var compressed = Data()
            var offset = 8
            while raw.count - offset >= 12 {
                let length = Int(word(offset))
                guard length <= raw.count - offset - 12,
                    crc32(0, bytes.baseAddress! + offset + 4, UInt32(length + 4)) == word(offset + 8 + length)
                else { return nil }
                let type = word(offset + 4)
                let start = offset + 8
                offset += length + 12
                switch type {
                case 0x49484452 where offset == 33: break  // IHDR
                case 0x49444154: compressed.append(contentsOf: bytes[start..<(start + length)])  // IDAT
                case 0x49454e44:  // IEND
                    guard length == 0, offset == raw.count, !compressed.isEmpty else { return nil }
                    return inflateImage(compressed, width: width, height: height, channels: channels)
                case 0x74524e53, 0x6163544c: return nil  // tRNS, acTL
                default:
                    guard type & 0x20000000 != 0 else { return nil }  // Unknown critical chunk.
                }
            }
            return nil
        }
    }

    private static func inflateImage(_ compressed: Data, width: Int, height: Int, channels: Int) -> CGImage? {
        let stride = width * channels
        let count = (stride + 1) * height
        var pixels = Data(count: count)
        let success = pixels.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Bool in
            let out = buffer.bindMemory(to: UInt8.self)
            var length = uLongf(count)
            let status = compressed.withUnsafeBytes { input in
                uncompress(
                    out.baseAddress, &length, input.bindMemory(to: UInt8.self).baseAddress, uLong(input.count))
            }
            guard status == Z_OK, length == count else { return false }

            // Undo each scanline's filter in place, removing its filter byte.
            for row in 0..<height {
                let start = row * stride
                let filter = out[start + row]
                guard filter <= 4 else { return false }
                for x in 0..<stride {
                    let i = start + x
                    let left = x >= channels ? out[i - channels] : 0
                    let above = row > 0 ? out[i - stride] : 0
                    let predictor: UInt8
                    switch filter {
                    case 0: predictor = 0
                    case 1: predictor = left
                    case 2: predictor = above
                    case 3: predictor = UInt8((Int(left) + Int(above)) / 2)
                    default:
                        let corner = row > 0 && x >= channels ? out[i - stride - channels] : 0
                        predictor = paeth(left, above, corner)
                    }
                    out[i] = out[i + row + 1] &+ predictor
                }
            }
            return true
        }
        guard success, let space = CGColorSpace(name: CGColorSpace.sRGB),
            let provider = CGDataProvider(data: pixels as CFData)
        else { return nil }
        let alpha: CGImageAlphaInfo = channels == 4 ? .last : .none
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: channels * 8,
            bytesPerRow: stride, space: space, bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private static func paeth(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> UInt8 {
        let p = Int(a) + Int(b) - Int(c)
        let da = abs(p - Int(a)), db = abs(p - Int(b)), dc = abs(p - Int(c))
        if da <= db && da <= dc { return a }
        return db <= dc ? b : c
    }
}
