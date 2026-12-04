/// A snapshot of one display in the virtual desktop.
public struct Monitor: Equatable, Sendable {
    public let name: String
    public let position: PhysicalPosition
    public let size: PhysicalSize
    public let scaleFactor: Double
    public let refreshRateMillihertz: UInt32?
    public let isPrimary: Bool
}
