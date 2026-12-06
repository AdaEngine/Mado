#if os(Linux)
/// An X11 or Wayland window confined to its `LinuxThreadEventLoop` thread.
public final class LinuxThreadWindow {
    public let id: WindowID
    private let window: any LinuxWindowControls
    private let owner: LinuxLoopThread

    init(id: WindowID, native: any LinuxWindowControls, owner: LinuxLoopThread) {
        self.id = id
        window = native
        self.owner = owner
    }

    var native: any LinuxWindowControls { owner.check(); return window }

    public var nativeHandle: NativeWindowHandle? { native.nativeHandle }
    public var title: String { native.title }
    public var surfaceSize: PhysicalSize { native.surfaceSize }
    public var surfacePosition: PhysicalPosition { native.surfacePosition }
    public var outerPosition: PhysicalPosition { native.outerPosition }
    public var outerSize: PhysicalSize { native.outerSize }
    public var scaleFactor: Double { native.scaleFactor }
    public var isVisible: Bool { native.isVisible }
    public var isDecorated: Bool { native.isDecorated }
    public var isResizable: Bool { native.isResizable }
    public var isMaximized: Bool { native.isMaximized }
    public var isMinimized: Bool { native.isMinimized }
    public var isFullscreen: Bool { native.isFullscreen }
    public var hasFocus: Bool { native.hasFocus }
    public var currentMonitor: Monitor? { native.currentMonitor }

    public func setLinuxDropHandler(_ handler: ((LinuxDragUpdate) -> LinuxDropDecision?)?) {
        native.linuxDropHandler = handler
    }

    public func setTitle(_ title: String) { native.setTitle(title) }
    public func setVisible(_ visible: Bool) { native.setVisible(visible) }
    public func setDecorations(_ decorated: Bool) { native.setDecorations(decorated) }
    public func setResizable(_ resizable: Bool) { native.setResizable(resizable) }
    public func setMaximized(_ maximized: Bool) { native.setMaximized(maximized) }
    public func setMinimized(_ minimized: Bool) { native.setMinimized(minimized) }
    public func setFullscreen(_ fullscreen: Bool) { native.setFullscreen(fullscreen) }
    public func x11VideoModes(on monitor: Monitor? = nil) -> [X11VideoMode] { native.x11VideoModes(on: monitor) }
    public func setExclusiveFullscreen(_ mode: X11VideoMode?) throws { try native.setLinuxExclusiveFullscreen(mode) }
    public func setBorderlessFullscreen(on monitor: Monitor? = nil) throws { try native.setLinuxBorderlessFullscreen(on: monitor) }
    public func setWindowIcon(_ icon: WindowImage?) throws { try native.setWindowIcon(icon) }
    public func setSurfaceResizeIncrements(_ increments: SurfaceSize?) throws { try native.setSurfaceResizeIncrements(increments) }
    public func setTheme(_ theme: WindowTheme?) { native.setLinuxTheme(theme) }
    public func repositionWaylandPopup(_ positioner: WaylandPopupPositioner) throws { try native.repositionWaylandPopup(positioner) }
    public func setCursor(_ icon: CursorIcon?) { native.setCursor(icon) }
    public func setOuterPosition(_ position: PhysicalPosition) { native.setOuterPosition(position) }
    public func requestSurfaceSize(_ size: SurfaceSize) { native.requestSurfaceSize(size) }
    public func setMinSurfaceSize(_ size: SurfaceSize?) { native.setMinSurfaceSize(size) }
    public func setMaxSurfaceSize(_ size: SurfaceSize?) { native.setMaxSurfaceSize(size) }
    public func setCursorGrab(_ mode: CursorGrabMode) throws { try native.setCursorGrab(mode) }
    public func setCursorPosition(_ position: PhysicalPosition) throws { try native.setCursorPosition(position) }
    public func setCursorHitTest(_ enabled: Bool) throws { try native.setCursorHitTest(enabled) }
    public func dragWindow() throws { try native.startWindowDrag(nil) }
    public func dragResizeWindow(_ direction: ResizeDirection) throws { try native.startWindowDrag(direction) }
    public func showWindowMenu(at position: PhysicalPosition) throws { try native.showWindowMenu(at: position) }
    public func setWindowLevel(_ level: WindowLevel) throws { try native.setWindowLevel(level) }
    public func requestUserAttention(_ attention: UserAttention?) throws { try native.requestUserAttention(attention) }
    public func requestActivationToken(_ completion: @escaping (String?) -> Void) throws {
        try native.requestActivationToken(completion)
    }
    public func activate(with token: String? = nil) throws { try native.activate(with: token) }
    public func setIMEEnabled(_ enabled: Bool) throws { try native.setIMEEnabled(enabled) }
    public func setIMECursorArea(position: PhysicalPosition, size: PhysicalSize) throws {
        try native.setIMECursorArea(position: position, size: size)
    }
    public func setIMESurroundingText(_ text: String, selection: Range<Int>) throws {
        try native.setIMESurroundingText(IMESurroundingText(text, selection: selection))
    }
    public func prePresentNotify() { native.prePresentNotify() }

    /// Releases an armed frame callback when the renderer could not commit a buffer.
    public func cancelPresentNotify() { native.cancelPresentNotify() }
    public func requestRedraw() { native.requestRedraw() }
    public func requestClose() { native.requestClose() }
    public func destroy() { native.destroy() }
}
#endif
