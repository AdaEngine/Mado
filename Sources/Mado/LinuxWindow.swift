#if os(Linux)
public enum X11WindowType: String, Sendable {
    case normal = "NORMAL", dialog = "DIALOG", utility = "UTILITY", toolbar = "TOOLBAR", splash = "SPLASH"
    case dock = "DOCK", desktop = "DESKTOP", menu = "MENU", dropdownMenu = "DROPDOWN_MENU"
    case popupMenu = "POPUP_MENU", tooltip = "TOOLTIP", notification = "NOTIFICATION"
}

public struct WaylandPopupPositioner: Equatable, Sendable {
    public enum Anchor: UInt32, Sendable {
        case none = 0, top, bottom, left, right, topLeft, bottomLeft, topRight, bottomRight
    }

    public struct Constraints: OptionSet, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        public static let slideX = Self(rawValue: 1 << 0)
        public static let slideY = Self(rawValue: 1 << 1)
        public static let flipX = Self(rawValue: 1 << 2)
        public static let flipY = Self(rawValue: 1 << 3)
        public static let resizeX = Self(rawValue: 1 << 4)
        public static let resizeY = Self(rawValue: 1 << 5)
    }

    public var anchorPosition: PhysicalPosition
    public var anchorSize: PhysicalSize
    public var anchor: Anchor = .bottomLeft
    public var gravity: Anchor = .bottomRight
    public var offset = PhysicalPosition(x: 0, y: 0)
    public var constraints: Constraints = [.flipX, .flipY, .slideX, .slideY]

    /// Positions and sizes use the parent surface's logical coordinates.
    public init(anchorPosition: PhysicalPosition, anchorSize: PhysicalSize) {
        self.anchorPosition = anchorPosition
        self.anchorSize = anchorSize
    }
}

public enum WaylandWindowRole: Equatable, Sendable {
    case dialog(parent: WindowID, modal: Bool)
    case popup(parent: WindowID, positioner: WaylandPopupPositioner, grab: Bool)

    var parent: WindowID {
        switch self {
        case .dialog(let parent, _), .popup(let parent, _, _): parent
        }
    }
}

public struct LinuxWindowOptions: Equatable, Sendable {
    public var applicationID: String?
    public var instanceName: String?
    public var activationToken: String?
    /// Ordered list of transfer formats accepted by this window.
    public var dropFormats = ["text/uri-list"]
    public var dropAction: LinuxDragAction = .copy
    public var x11Screen: Int32?
    public var x11Visual: UInt?
    public var x11ParentWindow: UInt?
    /// Marks a toplevel as owned by another X11 window without embedding its surface.
    public var x11TransientFor: UInt?
    public var x11Modal = false
    public var x11OverrideRedirect = false
    public var x11WindowTypes: [X11WindowType] = []
    public var x11WindowIcon: WindowImage?
    public var x11BaseSize: SurfaceSize?
    public var x11ResizeIncrements: SurfaceSize?
    public var theme: WindowTheme?
    public var waylandRole: WaylandWindowRole?
    public var waylandPreferClientDecorations = false
    public init() {}
}

protocol LinuxWindowControls: AnyObject {
    var nativeHandle: NativeWindowHandle? { get }
    var surfaceSize: PhysicalSize { get }
    var outerPosition: PhysicalPosition { get }
    var scaleFactor: Double { get }
    var isVisible: Bool { get }
    var isMaximized: Bool { get }
    var isMinimized: Bool { get }
    var isFullscreen: Bool { get }
    var currentMonitor: Monitor? { get }
    var title: String { get }
    var hasFocus: Bool { get }
    var outerSize: PhysicalSize { get }
    var surfacePosition: PhysicalPosition { get }
    var isResizable: Bool { get }
    var isDecorated: Bool { get }
    var linuxDropHandler: LinuxDropHandler? { get set }
    func setMinSurfaceSize(_ size: SurfaceSize?)
    func setMaxSurfaceSize(_ size: SurfaceSize?)
    func setCursorGrab(_ mode: CursorGrabMode) throws
    func setCursorPosition(_ position: PhysicalPosition) throws
    func setCursorHitTest(_ enabled: Bool) throws
    func startWindowDrag(_ direction: ResizeDirection?) throws
    func showWindowMenu(at position: PhysicalPosition) throws
    func setWindowLevel(_ level: WindowLevel) throws
    func requestUserAttention(_ attention: UserAttention?) throws
    func requestActivationToken(_ deliver: @escaping (String?) -> Void) throws
    func activate(with token: String?) throws
    func prePresentNotify()
    func cancelPresentNotify()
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

extension LinuxWindowControls {
    var outerSize: PhysicalSize { surfaceSize }
    var surfacePosition: PhysicalPosition { PhysicalPosition(x: 0, y: 0) }
    func setWindowLevel(_ level: WindowLevel) throws { throw MadoError.operationUnavailable("Window stacking level") }
    func requestUserAttention(_ attention: UserAttention?) throws { throw MadoError.operationUnavailable("Window attention") }
    func requestActivationToken(_ deliver: @escaping (String?) -> Void) throws {
        throw MadoError.operationUnavailable("Desktop activation token")
    }
    func prePresentNotify() {}
    func cancelPresentNotify() {}

    func x11VideoModes(on monitor: Monitor? = nil) -> [X11VideoMode] {
        (self as? X11Window)?.videoModes(on: monitor) ?? []
    }
    func setLinuxExclusiveFullscreen(_ mode: X11VideoMode?) throws {
        guard let window = self as? X11Window else { throw MadoError.operationUnavailable("Exclusive fullscreen on Wayland") }
        try window.setExclusiveFullscreen(mode)
    }
    func setLinuxBorderlessFullscreen(on monitor: Monitor?) throws {
        if let window = self as? X11Window { try window.setBorderlessFullscreen(on: monitor) }
        else if let window = self as? WaylandWindow { try window.setBorderlessFullscreen(on: monitor) }
    }
    func setWindowIcon(_ icon: WindowImage?) throws {
        guard let window = self as? X11Window else { throw MadoError.operationUnavailable("Window icon on Wayland") }
        try window.setIcon(icon)
    }
    func setSurfaceResizeIncrements(_ increments: SurfaceSize?) throws {
        guard let window = self as? X11Window else { throw MadoError.operationUnavailable("Resize increments on Wayland") }
        window.setResizeIncrements(increments)
    }
    func setLinuxTheme(_ theme: WindowTheme?) {
        if let window = self as? X11Window { window.setTheme(theme) }
        if let window = self as? WaylandWindow { window.setTheme(theme) }
    }
    func repositionWaylandPopup(_ positioner: WaylandPopupPositioner) throws {
        guard let window = self as? WaylandWindow else { throw MadoError.operationUnavailable("Wayland popup") }
        try window.repositionPopup(positioner)
    }
}

public extension Window {
    private var linuxWindow: any LinuxWindowControls { native as! any LinuxWindowControls }
    var title: String { linuxWindow.title }
    var hasFocus: Bool { linuxWindow.hasFocus }
    var outerSize: PhysicalSize { linuxWindow.outerSize }
    var surfacePosition: PhysicalPosition { linuxWindow.surfacePosition }
    var isResizable: Bool { linuxWindow.isResizable }
    var isDecorated: Bool { linuxWindow.isDecorated }
    /// Evaluate a drop offer on entry and movement. A nil decision rejects the current offer.
    /// Passing nil restores the policy from the window attributes.
    func setLinuxDropHandler(_ handler: (@MainActor (LinuxDragUpdate) -> LinuxDropDecision?)?) {
        linuxWindow.linuxDropHandler = handler.map { action in
            { update in MainActor.assumeIsolated { action(update) } }
        }
    }
    func x11VideoModes(on monitor: Monitor? = nil) -> [X11VideoMode] { linuxWindow.x11VideoModes(on: monitor) }
    func setExclusiveFullscreen(_ mode: X11VideoMode?) throws { try linuxWindow.setLinuxExclusiveFullscreen(mode) }
    /// Fullscreen using the current video mode of the selected monitor.
    func setBorderlessFullscreen(on monitor: Monitor? = nil) throws { try linuxWindow.setLinuxBorderlessFullscreen(on: monitor) }
    func setWindowIcon(_ icon: WindowImage?) throws { try linuxWindow.setWindowIcon(icon) }
    func setSurfaceResizeIncrements(_ increments: SurfaceSize?) throws { try linuxWindow.setSurfaceResizeIncrements(increments) }
    func setTheme(_ theme: WindowTheme?) { linuxWindow.setLinuxTheme(theme) }
    func repositionWaylandPopup(_ positioner: WaylandPopupPositioner) throws { try linuxWindow.repositionWaylandPopup(positioner) }
    func setMinSurfaceSize(_ size: SurfaceSize?) { linuxWindow.setMinSurfaceSize(size) }
    func setMaxSurfaceSize(_ size: SurfaceSize?) { linuxWindow.setMaxSurfaceSize(size) }
    func setCursorGrab(_ mode: CursorGrabMode) throws { try linuxWindow.setCursorGrab(mode) }
    func setCursorPosition(_ position: PhysicalPosition) throws { try linuxWindow.setCursorPosition(position) }
    func setCursorHitTest(_ enabled: Bool) throws { try linuxWindow.setCursorHitTest(enabled) }
    func dragWindow() throws { try linuxWindow.startWindowDrag(nil) }
    func dragResizeWindow(_ direction: ResizeDirection) throws { try linuxWindow.startWindowDrag(direction) }
    func showWindowMenu(at position: PhysicalPosition) throws { try linuxWindow.showWindowMenu(at: position) }
    func setWindowLevel(_ level: WindowLevel) throws { try linuxWindow.setWindowLevel(level) }
    func requestUserAttention(_ attention: UserAttention?) throws { try linuxWindow.requestUserAttention(attention) }
    func requestActivationToken(_ deliver: @escaping @MainActor (String?) -> Void) throws {
        try linuxWindow.requestActivationToken { token in MainActor.assumeIsolated { deliver(token) } }
    }
    func activate(with token: String? = nil) throws { try linuxWindow.activate(with: token) }
    /// Lets the compositor throttle redraws until the next Wayland frame.
    func prePresentNotify() { linuxWindow.prePresentNotify() }
}
#endif
