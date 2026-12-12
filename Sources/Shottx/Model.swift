import AppKit

enum Tool: String, Codable, CaseIterable {
    case select, arrow, text, rect, pen, magnify, blur, highlight, spotlight, counter, oval, line, ruler, overlay,
        guide
}
struct Mark: Codable {
    var mask: CGRect? = nil
    // The annotation bounds at crop time let a later resize carry the same
    // visible portion of an image, including when a handle crosses its anchor.
    var maskFrame: CGRect? = nil
    var tool: Tool
    var a: CGPoint
    var b: CGPoint
    var points: [CGPoint] = []
    var color: UInt32 = 0xff493e  // 0xRRGGBB
    var weight: CGFloat = 4
    var opacity: CGFloat = 1
    var style: Int = 0
    var text: String = ""
    var font: String = ""
    var bend: CGPoint? = nil  // quadratic control
    var asset: UUID? = nil
    var turns: Int = 0  // clockwise quarter turns for text and overlay inside rect
    var sketchSeed: UInt32? = nil
    var smoothing: Int? = nil
    // A text-only patch has transparent holes for everything Vision did not match.
    // Earlier documents store a full replacement rectangle instead.
    var isolatedText: Bool? = nil
    var rect: CGRect { CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y)) }
}
struct Page: Codable {
    var id = UUID()
    var baseMask: CGRect? = nil
    var base: UUID
    var crop: CGRect
    var marks: [Mark] = []
    // Bringing an earlier badge to the front must not restart numbering.
    var lastCounter: Int? = nil
    var scale: CGFloat = 1
    var source: String = ""
}
