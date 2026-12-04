#if os(Linux)
public enum TabletToolKind: Equatable, Sendable {
    case pen, eraser, brush, pencil, airbrush, finger, mouse, lens, unknown
}

public struct TabletToolDetails: Equatable, Sendable {
    public let kind: TabletToolKind
    public let tabletID: UInt32?
    public let serial: UInt64?
    public let hardwareID: UInt64?
    /// Distance from the tablet, normalized to 0...1 when available.
    public let distance: Double?
    /// Current barrel slider value, normalized to -1...1.
    public let tangentialPressure: Double?
    /// Clockwise rotation in degrees.
    public let rotationDegrees: Double?
}

public enum TabletToolButton: Equatable, Sendable {
    case contact, primary, secondary, tertiary, other(UInt32)
}

public struct TabletPadEvent: Equatable, Sendable {
    public enum Input: Equatable, Sendable {
        case entered(tabletID: UInt32?)
        case left
        case removed
        case button(index: UInt32, state: ElementState)
        case mode(group: UInt32, mode: UInt32)
        /// A nil angle ends the sequence. Angles are clockwise degrees.
        case ring(index: UInt32, angle: Double?, finger: Bool)
        /// A nil position ends the sequence. Positions are normalized to 0...1.
        case strip(index: UInt32, position: Double?, finger: Bool)
        /// Relative dial motion in logical detents.
        case dial(index: UInt32, delta: Double)
    }

    public let id: UInt32
    public let input: Input
}
#endif
