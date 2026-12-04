#if os(Windows)
public enum WindowAnchor: Sendable {
    case center, top, bottom, left, right, topLeft, topRight, bottomLeft, bottomRight

    var fractions: (x: Double, y: Double) {
        switch self {
        case .center: (0.5, 0.5)
        case .top: (0.5, 0)
        case .bottom: (0.5, 1)
        case .left: (0, 0.5)
        case .right: (1, 0.5)
        case .topLeft: (0, 0)
        case .topRight: (1, 0)
        case .bottomLeft: (0, 1)
        case .bottomRight: (1, 1)
        }
    }
}

public struct WindowConstraintAdjustment: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let flipX = Self(rawValue: 1)
    public static let flipY = Self(rawValue: 2)
    public static let slideX = Self(rawValue: 4)
    public static let slideY = Self(rawValue: 8)
    public static let resizeX = Self(rawValue: 16)
    public static let resizeY = Self(rawValue: 32)
}

public struct WindowsWindowPositioner: Equatable, Sendable {
    public var anchor: WindowAnchor
    /// Origin of the anchor rectangle in the owner's client area, in physical pixels.
    public var anchorPosition: PhysicalPosition
    public var anchorSize: PhysicalSize
    /// The direction the popup extends away from its anchor point.
    public var gravity: WindowAnchor
    public var offset: PhysicalPosition
    public var adjustments: WindowConstraintAdjustment

    public init(anchor: WindowAnchor = .center,
                anchorPosition: PhysicalPosition = PhysicalPosition(x: 0, y: 0),
                anchorSize: PhysicalSize = PhysicalSize(width: 1, height: 1),
                gravity: WindowAnchor = .center, offset: PhysicalPosition = PhysicalPosition(x: 0, y: 0),
                adjustments: WindowConstraintAdjustment = []) {
        self.anchor = anchor
        self.anchorPosition = anchorPosition
        self.anchorSize = anchorSize
        self.gravity = gravity
        self.offset = offset
        self.adjustments = adjustments
    }

    func place(owner: PhysicalPosition, window: PhysicalSize, clipX: ClosedRange<Int32>,
               clipY: ClosedRange<Int32>) -> (x: Int32, y: Int32, width: Int32, height: Int32) {
        let a = anchor.fractions
        let g = gravity.fractions
        let x = placeAxis(start: Double(owner.x) + Double(anchorPosition.x) + Double(offset.x),
                          anchorSize: Double(anchorSize.width), extent: Double(window.width),
                          anchor: a.x, gravity: g.x, clip: clipX, flags: (.flipX, .slideX, .resizeX))
        let y = placeAxis(start: Double(owner.y) + Double(anchorPosition.y) + Double(offset.y),
                          anchorSize: Double(anchorSize.height), extent: Double(window.height),
                          anchor: a.y, gravity: g.y, clip: clipY, flags: (.flipY, .slideY, .resizeY))
        return (x.origin, y.origin, x.extent, y.extent)
    }

    private func placeAxis(start: Double, anchorSize: Double, extent: Double,
                           anchor: Double, gravity: Double, clip: ClosedRange<Int32>,
                           flags: (flip: WindowConstraintAdjustment, slide: WindowConstraintAdjustment,
                                   resize: WindowConstraintAdjustment)) -> (origin: Int32, extent: Int32) {
        let low = Double(clip.lowerBound), high = Double(clip.upperBound)
        func fits(_ origin: Double) -> Bool { origin >= low && origin + extent <= high }
        var origin = start + anchorSize * anchor - extent * (1 - gravity)
        if adjustments.contains(flags.flip) && !fits(origin) {
            let opposite = start + anchorSize * (1 - anchor) - extent * gravity
            if fits(opposite) { origin = opposite }
        }
        if adjustments.contains(flags.slide) && !fits(origin) { origin = max(low, min(origin, high - extent)) }
        var length = extent
        if adjustments.contains(flags.resize) && !fits(origin) {
            let end = min(high, origin + extent)
            origin = max(origin, low)
            length = max(0, end - origin)
        }
        return (Int32(clamping: Int64(origin.rounded())), Int32(clamping: Int64(length.rounded())))
    }
}
#endif
