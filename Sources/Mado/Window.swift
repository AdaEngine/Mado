import Foundation

/// Identifies a window in application callbacks.
public struct WindowID: Equatable, Hashable, Sendable {
    private let value: UUID

    init() { value = UUID() }
}

public enum CursorIcon: Equatable, Sendable {
    case arrow, text, crosshair, pointingHand, wait, move, notAllowed
    case resizeHorizontal, resizeVertical
}

public enum WindowLevel: Sendable { case normal, alwaysOnTop, alwaysOnBottom }
public enum CursorGrabMode: Sendable { case none, confined, locked }
public enum ResizeDirection: Sendable {
    case north, northEast, east, southEast, south, southWest, west, northWest
}
public enum UserAttention: Sendable { case informational, critical }

public struct WindowImage: Equatable, Sendable {
    let size: PhysicalSize
    let rgba: [UInt8]

    public init(size: PhysicalSize, rgba: [UInt8]) throws {
        let pixels = UInt64(size.width) * UInt64(size.height)
        guard pixels > 0, pixels <= UInt64(Int.max / 4), rgba.count == Int(pixels) * 4 else {
            throw MadoError.operationUnavailable("Invalid RGBA image size")
        }
        self.size = size
        self.rgba = rgba
    }
}

/// A borrowed platform handle for connecting a renderer to a live surface.
public enum NativeWindowHandle {
    case win32(UnsafeMutableRawPointer)
    case x11(display: OpaquePointer, window: UInt)
    case wayland(display: OpaquePointer, surface: OpaquePointer)
    case web(canvasID: UInt32)
    case android(UnsafeMutableRawPointer)
    #if os(macOS)
    /// A borrowed AppKit `NSView`, valid while the surface is live.
    case appKit(UnsafeMutableRawPointer)
    #endif
    #if os(iOS) || os(visionOS)
    /// A borrowed UIKit `UIView`, valid while the surface is live.
    case uiKit(UnsafeMutableRawPointer)
    #endif
}

/// Initial settings for a window or host-managed surface.
public struct WindowAttributes: Equatable, Sendable {
    public var title: String
    public var surfaceSize: SurfaceSize
    public var minSurfaceSize: SurfaceSize?
    public var maxSurfaceSize: SurfaceSize?
    public var position: PhysicalPosition?
    public var isVisible: Bool
    public var isResizable: Bool
    public var hasDecorations: Bool
    public var isMaximized: Bool
    public var isFullscreen: Bool
    #if os(macOS)
    public var appKit = AppKitWindowOptions()
    #endif
    #if os(Windows)
    public var windows = WindowsWindowOptions()
    #endif
    #if os(Linux)
    public var linux = LinuxWindowOptions()
    #endif

    public init(
        title: String = "Mado",
        surfaceSize: SurfaceSize = .logical(LogicalSize(width: 800, height: 600)),
        minSurfaceSize: SurfaceSize? = nil,
        maxSurfaceSize: SurfaceSize? = nil,
        position: PhysicalPosition? = nil,
        isVisible: Bool = true,
        isResizable: Bool = true,
        hasDecorations: Bool = true,
        isMaximized: Bool = false,
        isFullscreen: Bool = false
    ) {
        self.title = title
        self.surfaceSize = surfaceSize
        self.minSurfaceSize = minSurfaceSize
        self.maxSurfaceSize = maxSurfaceSize
        self.position = position
        self.isVisible = isVisible
        self.isResizable = isResizable
        self.hasDecorations = hasDecorations
        self.isMaximized = isMaximized
        self.isFullscreen = isFullscreen
    }
}

@MainActor
protocol NativeWindow: AnyObject {
    var nativeHandle: NativeWindowHandle? { get }
    var surfaceSize: PhysicalSize { get }
    var outerPosition: PhysicalPosition { get }
    var scaleFactor: Double { get }
    var isVisible: Bool { get }
    var isMaximized: Bool { get }
    var isMinimized: Bool { get }
    var isFullscreen: Bool { get }
    var currentMonitor: Monitor? { get }
    func setTitle(_ title: String)
    func setVisible(_ visible: Bool)
    func setResizable(_ resizable: Bool)
    func setDecorations(_ decorated: Bool)
    func setMaximized(_ maximized: Bool)
    func setMinimized(_ minimized: Bool)
    func setFullscreen(_ fullscreen: Bool)
    func setCursor(_ icon: CursorIcon?)
    func setIMEEnabled(_ enabled: Bool) throws
    func setIMECursorArea(position: PhysicalPosition, size: PhysicalSize) throws
    func setIMESurroundingText(_ context: IMESurroundingText) throws
    func setOuterPosition(_ position: PhysicalPosition)
    func requestSurfaceSize(_ size: SurfaceSize)
    func requestRedraw()
    func requestClose()
    func destroy()
}

extension NativeWindow {
    func setIMEEnabled(_ enabled: Bool) throws { throw MadoError.operationUnavailable("IME") }
    func setIMECursorArea(position: PhysicalPosition, size: PhysicalSize) throws {
        throw MadoError.operationUnavailable("IME cursor area")
    }
    func setIMESurroundingText(_ context: IMESurroundingText) throws {
        throw MadoError.operationUnavailable("IME surrounding text")
    }
}

/// A surface for receiving input and presenting frames on the main event loop.
@MainActor
public final class Window {
    public nonisolated let id: WindowID
    let native: any NativeWindow

    init(id: WindowID, native: any NativeWindow) {
        self.id = id
        self.native = native
    }

    /// A borrowed platform handle. Its lifetime ends when the window is destroyed.
    /// The current native handle. The window or host owns the underlying resource.
    public var nativeHandle: NativeWindowHandle? { native.nativeHandle }
    /// The drawable size, in physical pixels.
    public var surfaceSize: PhysicalSize { native.surfaceSize }
    public var outerPosition: PhysicalPosition { native.outerPosition }
    /// The number of physical pixels per logical unit.
    public var scaleFactor: Double { native.scaleFactor }
    public var isVisible: Bool { native.isVisible }
    public var isMaximized: Bool { native.isMaximized }
    public var isMinimized: Bool { native.isMinimized }
    public var isFullscreen: Bool { native.isFullscreen }
    public var currentMonitor: Monitor? { native.currentMonitor }

    public func setTitle(_ title: String) { native.setTitle(title) }
    public func setVisible(_ visible: Bool) { native.setVisible(visible) }
    public func setResizable(_ resizable: Bool) { native.setResizable(resizable) }
    public func setDecorations(_ decorated: Bool) { native.setDecorations(decorated) }
    public func setMaximized(_ maximized: Bool) { native.setMaximized(maximized) }
    public func setMinimized(_ minimized: Bool) { native.setMinimized(minimized) }
    public func setFullscreen(_ fullscreen: Bool) { native.setFullscreen(fullscreen) }
    /// Passing nil hides the cursor over this window's surface.
    public func setCursor(_ icon: CursorIcon?) { native.setCursor(icon) }
    /// Opts in to composition events. Unsupported backends throw `operationUnavailable`.
    public func setIMEEnabled(_ enabled: Bool) throws { try native.setIMEEnabled(enabled) }
    /// Positions the IME candidate popup using physical coordinates within the window surface.
    public func setIMECursorArea(position: PhysicalPosition, size: PhysicalSize) throws {
        try native.setIMECursorArea(position: position, size: size)
    }
    /// Supplies text around the active editor selection, with the range expressed in UTF-8 bytes.
    public func setIMESurroundingText(_ text: String, selection: Range<Int>) throws {
        try native.setIMESurroundingText(IMESurroundingText(text, selection: selection))
    }
    public func setOuterPosition(_ position: PhysicalPosition) { native.setOuterPosition(position) }
    public func requestSurfaceSize(_ size: SurfaceSize) { native.requestSurfaceSize(size) }
    /// Schedules a redraw event. Pending requests for the window can be combined.
    public func requestRedraw() { native.requestRedraw() }
    /// Sends a close request to the application's event handler.
    public func requestClose() { native.requestClose() }
    public func destroy() { native.destroy() }
}
