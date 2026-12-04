#if os(Windows)
import WinSDK

/// A window owned by a `WindowsThreadEventLoop`. Its methods run on the loop's thread.
public final class WindowsThreadWindow {
    public let id: WindowID
    private let owner: DWORD
    private let window: Win32Window

    init(id: WindowID, owner: DWORD, window: Win32Window) {
        self.id = id
        self.owner = owner
        self.window = window
    }

    private var native: Win32Window {
        precondition(GetCurrentThreadId() == owner, "Use this window on its owning thread")
        return window
    }

    public var nativeHandle: NativeWindowHandle? { native.nativeHandle }
    public var title: String { native.title }
    public var surfaceSize: PhysicalSize { native.surfaceSize }
    public var surfacePosition: PhysicalPosition { native.surfacePosition }
    public var outerSize: PhysicalSize { native.outerSize }
    public var outerPosition: PhysicalPosition { native.outerPosition }
    public var scaleFactor: Double { native.scaleFactor }
    public var currentMonitor: Monitor? { native.currentMonitor }
    public var isVisible: Bool { native.isVisible }
    public var isResizable: Bool { native.isResizable }
    public var isDecorated: Bool { native.isDecorated }
    public var isMinimized: Bool { native.isMinimized }
    public var isMaximized: Bool { native.isMaximized }
    public var isFullscreen: Bool { native.isFullscreen }
    public var hasFocus: Bool { native.hasFocus }
    public var enabledButtons: WindowButtons { native.enabledButtons }
    public var theme: WindowTheme { native.theme }
    public var isIMEEnabled: Bool { native.isIMEEnabled }
    public var exclusiveVideoMode: WindowsVideoMode? { native.exclusiveVideoMode }
    public var kind: WindowsWindowKind { native.kind }
    public var positioner: WindowsWindowPositioner? { native.positioner }

    public func setTitle(_ title: String) { native.setTitle(title) }
    public func setVisible(_ visible: Bool) { native.setVisible(visible) }
    public func setDecorations(_ decorated: Bool) { native.setDecorations(decorated) }
    public func setResizable(_ resizable: Bool) { native.setResizable(resizable) }
    public func setMinimized(_ minimized: Bool) { native.setMinimized(minimized) }
    public func setMaximized(_ maximized: Bool) { native.setMaximized(maximized) }
    public func setFullscreen(_ fullscreen: Bool) { native.setFullscreen(fullscreen) }
    public func setBorderlessFullscreen(on monitor: Monitor? = nil) throws { try native.setBorderlessFullscreen(on: monitor) }
    public func setExclusiveFullscreen(_ mode: WindowsVideoMode) throws { try native.setExclusiveFullscreen(mode) }
    public func setMinSurfaceSize(_ size: SurfaceSize?) { native.setMinSurfaceSize(size) }
    public func setMaxSurfaceSize(_ size: SurfaceSize?) { native.setMaxSurfaceSize(size) }
    public func setOuterPosition(_ position: PhysicalPosition) { native.setOuterPosition(position) }
    public func requestSurfaceSize(_ size: SurfaceSize) { native.requestSurfaceSize(size) }
    public func setPositioner(_ positioner: WindowsWindowPositioner?) throws { try native.setPositioner(positioner) }
    public func setDPISizePolicy(_ policy: ((WindowsDPIChange) -> PhysicalSize?)?) { native.dpiSizePolicy = policy }
    public func setDropPolicy(_ choose: ((WindowsDragUpdate) -> WindowsDropResponse?)?,
                              receive: ((WindowsDrop) -> Bool)? = nil) {
        native.setDropPolicy(choose, receive: receive)
    }
    public func setCursor(_ icon: CursorIcon?) { native.setCursor(icon) }
    public func setCursorVisible(_ visible: Bool) { native.setCursorVisible(visible) }
    public func setCursorGrab(_ mode: CursorGrabMode) throws { try native.setCursorGrab(mode) }
    public func setCursorPosition(_ position: PhysicalPosition) throws { try native.setCursorPosition(position) }
    public func setCursorHitTest(_ enabled: Bool) { native.cursorHitTest = enabled }
    public func setCustomCursor(_ image: WindowImage, hotspot: PhysicalPosition) throws {
        try native.setCustomCursor(image, hotspot: hotspot)
    }
    public func setIMEEnabled(_ enabled: Bool) throws { try native.setIMEEnabled(enabled) }
    public func setIMECursorArea(position: PhysicalPosition, size: PhysicalSize) throws {
        try native.setIMECursorArea(position: position, size: size)
    }
    public func resetDeadKeys() { native.resetDeadKeys() }
    public func focus() { native.focus() }
    public func setEnabled(_ enabled: Bool) { native.setEnabled(enabled) }
    public func setEnabledButtons(_ buttons: WindowButtons) { native.setEnabledButtons(buttons) }
    public func requestUserAttention(_ attention: UserAttention?) { native.requestUserAttention(attention) }
    public func setWindowLevel(_ level: WindowLevel) { native.setWindowLevel(level) }
    public func setTransparent(_ transparent: Bool) { native.setTransparent(transparent) }
    public func setContentProtected(_ protected: Bool) throws { try native.setContentProtected(protected) }
    public func setSkipTaskbar(_ skip: Bool) { native.setSkipTaskbar(skip) }
    public func setTheme(_ theme: WindowTheme?) { native.setTheme(theme) }
    public func setUseSystemScrollSpeed(_ enabled: Bool) { native.useSystemScrollSpeed = enabled }
    public func setUndecoratedShadow(_ enabled: Bool) throws { try native.setUndecoratedShadow(enabled) }
    public func setBackdrop(_ backdrop: WindowBackdrop) throws { try native.setBackdrop(backdrop) }
    public func setCornerPreference(_ corners: WindowCorners) throws { try native.setCornerPreference(corners) }
    public func setBorderColor(_ color: WindowColor?) throws { try native.setDWMColor(34, color) }
    public func setTitleBackgroundColor(_ color: WindowColor?) throws { try native.setDWMColor(35, color) }
    public func setTitleTextColor(_ color: WindowColor?) throws { try native.setDWMColor(36, color) }
    public func setWindowIcon(_ icon: WindowImage?) throws { try native.setIcon(icon, taskbar: false) }
    public func setTaskbarIcon(_ icon: WindowImage?) throws { try native.setIcon(icon, taskbar: true) }
    public func setIcon(file: String, forTaskbar: Bool = false) throws { try native.loadIcon(file: file, taskbar: forTaskbar) }
    public func setIcon(resource: WindowsIconResource, module: UInt? = nil, forTaskbar: Bool = false) throws {
        try native.loadIcon(resource: resource, module: module, taskbar: forTaskbar)
    }
    public func dragWindow() throws { try native.startSystemDrag(nil) }
    public func dragResizeWindow(_ direction: ResizeDirection) throws { try native.startSystemDrag(direction) }
    public func showWindowMenu(at position: PhysicalPosition) { native.showWindowMenu(at: position) }
    public func requestRedraw() { native.requestRedraw() }
    public func requestClose() { native.requestClose() }
    public func destroy() { native.destroy() }
}
#endif
