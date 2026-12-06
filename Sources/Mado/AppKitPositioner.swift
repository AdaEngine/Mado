#if os(macOS)
import AppKit

/// Places an AppKit child relative to its parent's content, using top-left coordinates in points.
public struct AppKitPositioner: Equatable, Sendable {
    public enum Edge: Equatable, Sendable {
        case start, center, end
        fileprivate var fraction: CGFloat { switch self { case .start: 0; case .center: 0.5; case .end: 1 } }
    }

    public struct Adjustment: OptionSet, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let flip = Self(rawValue: 1)
        public static let slide = Self(rawValue: 2)
        public static let resize = Self(rawValue: 4)
    }

    public var anchorRect: CGRect
    public var offset: CGPoint = .zero
    public var anchorX: Edge = .center
    public var anchorY: Edge = .center
    public var gravityX: Edge = .center
    public var gravityY: Edge = .center
    public var adjustX: Adjustment = []
    public var adjustY: Adjustment = []

    public init(anchorRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) { self.anchorRect = anchorRect }

    var isValid: Bool {
        [anchorRect.origin.x, anchorRect.origin.y, anchorRect.width, anchorRect.height, offset.x, offset.y]
            .allSatisfy { $0.isFinite && abs($0) <= CGFloat(Int32.max) }
    }

    func place(size: CGSize, clip: CGRect) -> CGRect {
        let x = Self.placeAxis(anchor: anchorRect.minX, span: anchorRect.width, fraction: anchorX.fraction,
                               gravity: gravityX.fraction, size: size.width, offset: offset.x,
                               limit: clip.minX...clip.maxX, adjust: adjustX)
        let y = Self.placeAxis(anchor: anchorRect.minY, span: anchorRect.height, fraction: anchorY.fraction,
                               gravity: gravityY.fraction, size: size.height, offset: offset.y,
                               limit: clip.minY...clip.maxY, adjust: adjustY)
        return CGRect(x: x.0, y: y.0, width: x.1, height: y.1)
    }

    private static func placeAxis(anchor: CGFloat, span: CGFloat, fraction: CGFloat, gravity: CGFloat,
                                  size: CGFloat, offset: CGFloat, limit: ClosedRange<CGFloat>,
                                  adjust: Adjustment) -> (CGFloat, CGFloat) {
        let lo = limit.lowerBound, hi = limit.upperBound
        func fits(_ origin: CGFloat) -> Bool { origin >= lo && origin + size <= hi }
        var origin = anchor + span * fraction - size * (1 - gravity) + offset
        let mirror = anchor + span * (1 - fraction) - size * gravity + offset
        if adjust.contains(.flip), !fits(origin), fits(mirror) { origin = mirror }
        if adjust.contains(.slide), !fits(origin) { origin = min(max(origin, lo), max(hi - size, lo)) }
        if adjust.contains(.resize), !fits(origin) {
            let start = max(origin, lo)
            return (start, max(0, min(origin + size, hi) - start))
        }
        return (origin, size)
    }
}
#endif
