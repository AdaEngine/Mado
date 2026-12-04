public struct PhysicalSize: Equatable, Hashable, Sendable {
    public var width: UInt32
    public var height: UInt32

    public init(width: UInt32, height: UInt32) {
        self.width = width
        self.height = height
    }

    public func logical(at scaleFactor: Double) -> LogicalSize {
        precondition(scaleFactor.isFinite && scaleFactor > 0)
        return LogicalSize(width: Double(width) / scaleFactor, height: Double(height) / scaleFactor)
    }
}

public struct LogicalSize: Equatable, Hashable, Sendable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    public func physical(at scaleFactor: Double) -> PhysicalSize {
        precondition(scaleFactor.isFinite && scaleFactor > 0)
        return PhysicalSize(
            width: Self.pixelCount(width * scaleFactor),
            height: Self.pixelCount(height * scaleFactor)
        )
    }

    private static func pixelCount(_ value: Double) -> UInt32 {
        guard value > 0 else { return 0 }
        return UInt32(min(value.rounded(), Double(UInt32.max)))
    }
}

public enum SurfaceSize: Equatable, Hashable, Sendable {
    case logical(LogicalSize)
    case physical(PhysicalSize)

    public func physical(at scaleFactor: Double) -> PhysicalSize {
        switch self {
        case .logical(let size): size.physical(at: scaleFactor)
        case .physical(let size): size
        }
    }
}

/// Pixel coordinates relative to the virtual desktop or window surface, depending on context.
public struct PhysicalPosition: Equatable, Hashable, Sendable {
    public var x: Int32
    public var y: Int32

    public init(x: Int32, y: Int32) {
        self.x = x
        self.y = y
    }
}

public struct PhysicalInsets: Equatable, Hashable, Sendable {
    public let top: UInt32
    public let left: UInt32
    public let bottom: UInt32
    public let right: UInt32

    public init(top: UInt32 = 0, left: UInt32 = 0, bottom: UInt32 = 0, right: UInt32 = 0) {
        self.top = top
        self.left = left
        self.bottom = bottom
        self.right = right
    }
}
