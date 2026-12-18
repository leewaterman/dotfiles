import AppKit

// The Qwen logo is Alibaba Cloud's trademark. It is used here only to name the
// served model and is not covered by this repository's license.
//
// Path data is the LobeHub icon set's qwen.svg (MIT), 24-unit viewBox, even-odd
// fill. SVG arcs were converted to cubic curves so no SVG decoding happens at runtime.
enum QwenMark {
    enum Segment {
        case move(CGFloat, CGFloat)
        case line(CGFloat, CGFloat)
        case curve(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)
        case close
    }

    static let viewBox: CGFloat = 24

    static let segments: [Segment] = [
        .move(19.713, 2.825),
        .line(13.806, 2.825),
        .curve(13.806, 2.574, 13.74, 2.322, 13.61, 2.097),
        .line(12.819, 0.728),
        .curve(12.558, 0.278, 12.079, 0.001, 11.559, 0),
        .line(9.979, 0),
        .curve(9.459, 0, 8.979, 0.275, 8.719, 0.728),
        .line(6.299, 4.918),
        .curve(6.039, 5.367, 6.039, 5.922, 6.299, 6.371),
        .line(7.09, 7.741),
        .curve(7.35, 8.189, 7.83, 8.468, 8.35, 8.468),
        .line(19.71, 8.468),
        .curve(20.23, 8.468, 20.71, 8.193, 20.97, 7.74),
        .line(21.76, 6.37),
        .curve(22.019, 5.921, 22.019, 5.368, 21.76, 4.919),
        .line(20.97, 3.549),
        .curve(20.709, 3.099, 20.23, 2.822, 19.71, 2.821),
        .close,
        .move(0.195, 9.905),
        .line(3.146, 15.02),
        .curve(2.926, 15.148, 2.743, 15.331, 2.615, 15.551),
        .line(1.824, 16.921),
        .curve(1.564, 17.37, 1.564, 17.924, 1.824, 18.373),
        .line(2.614, 19.743),
        .curve(2.874, 20.191, 3.354, 20.47, 3.874, 20.47),
        .line(8.714, 20.47),
        .curve(9.234, 20.47, 9.714, 20.195, 9.974, 19.742),
        .line(10.764, 18.372),
        .curve(11.023, 17.923, 11.023, 17.37, 10.764, 16.921),
        .line(5.086, 7.083),
        .curve(4.825, 6.633, 4.346, 6.356, 3.826, 6.355),
        .line(2.246, 6.355),
        .curve(1.726, 6.355, 1.246, 6.631, 0.986, 7.083),
        .line(0.196, 8.453),
        .curve(-0.064, 8.902, -0.064, 9.456, 0.196, 9.905),
        .move(16.084, 23.272),
        .line(19.035, 18.157),
        .curve(19.252, 18.282, 19.504, 18.353, 19.763, 18.353),
        .line(21.345, 18.353),
        .curve(21.865, 18.353, 22.345, 18.078, 22.605, 17.625),
        .line(23.395, 16.255),
        .curve(23.654, 15.806, 23.654, 15.253, 23.395, 14.804),
        .line(20.975, 10.613),
        .curve(20.715, 10.164, 20.235, 9.887, 19.716, 9.885),
        .line(18.134, 9.885),
        .curve(17.614, 9.885, 17.134, 10.161, 16.875, 10.613),
        .line(11.197, 20.451),
        .curve(10.937, 20.9, 10.937, 21.454, 11.197, 21.903),
        .line(11.987, 23.273),
        .curve(12.247, 23.721, 12.727, 24, 13.247, 24),
        .line(14.829, 24),
        .curve(15.349, 24, 15.829, 23.725, 16.089, 23.272),
        .close,
    ]

    static func path(in size: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        path.windingRule = .evenOdd
        let k = size / viewBox
        // The SVG's y axis points down; the drawing handler's points up.
        func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x * k, y: size - y * k) }
        for segment in segments {
            switch segment {
            case let .move(x, y): path.move(to: p(x, y))
            case let .line(x, y): path.line(to: p(x, y))
            case let .curve(x1, y1, x2, y2, x, y): path.curve(to: p(x, y), controlPoint1: p(x1, y1), controlPoint2: p(x2, y2))
            case .close: path.close()
            }
        }
        return path
    }

    /// Monochrome template image by default (macOS tints it for the menu bar);
    /// a color draws as that color, resolved at draw time against the appearance.
    static func image(size: CGFloat = 15, color: ((NSAppearance) -> NSColor)? = nil) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
            (color?(NSAppearance.currentDrawing()) ?? .black).setFill()
            path(in: size).fill()
            return true
        }
        image.isTemplate = color == nil
        return image
    }
}
