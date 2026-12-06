#if os(Windows)
import WinSDK

public struct WindowButtons: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let close = WindowButtons(rawValue: 1)
    public static let minimize = WindowButtons(rawValue: 2)
    public static let maximize = WindowButtons(rawValue: 4)
    public static let all: WindowButtons = [.close, .minimize, .maximize]
}

public enum WindowBackdrop: UInt32, Sendable { case automatic, none, mica, acrylic, tabbed }
public enum WindowCorners: UInt32, Sendable { case system, square, rounded, smallRounded }
public enum WindowsWindowKind: Sendable { case window, popup, dialog }
public enum WindowsIconResource: Equatable, Sendable { case id(UInt16), name(String) }
public enum WindowsIMECapabilities: Equatable, Sendable { case cursorArea }

public struct WindowsDPIChange: Sendable {
    public let oldScaleFactor: Double
    public let newScaleFactor: Double
    public let suggestedSurfaceSize: PhysicalSize
}

public struct WindowColor: Equatable, Sendable {
    let value: UInt32
    public init(red: UInt8, green: UInt8, blue: UInt8) {
        value = UInt32(red) | UInt32(green) << 8 | UInt32(blue) << 16
    }
}

public struct WindowsWindowOptions: Equatable, Sendable {
    /// A borrowed HWND for an owned top-level window or a child window.
    public var owner: UInt?
    public var isChild = false
    public var kind: WindowsWindowKind = .window
    public var modal = false
    public var className: String?
    public var positioner: WindowsWindowPositioner?
    /// A borrowed HMENU. Keep it alive while the window uses it.
    public var menu: UInt?
    public var buttons: WindowButtons = .all
    public var level: WindowLevel = .normal
    public var theme: WindowTheme?
    public var skipTaskbar = false
    public var acceptFileDrops = true
    public var noRedirectionBitmap = false
    public var clipChildren = true
    public var transparent = false
    /// Controls activation on mouse clicks and on ordinary shows of top-level windows.
    /// Explicit focus, maximize, and restore requests can activate the window.
    public var activate = true
    public var icon: WindowImage?
    public var taskbarIcon: WindowImage?
    public var backdrop: WindowBackdrop?
    public var corners: WindowCorners?
    public var borderColor: WindowColor?
    public var titleBackgroundColor: WindowColor?
    public var titleTextColor: WindowColor?

    public init() {}
}

public extension Window {
    private var win32: Win32Window { native as! Win32Window }
    var title: String { win32.title }
    var outerSize: PhysicalSize { win32.outerSize }
    /// Win32 client coordinates exclude the native non-client area.
    var safeArea: PhysicalInsets { PhysicalInsets() }
    /// Offset from the outer window's origin to the client surface.
    var surfacePosition: PhysicalPosition { win32.surfacePosition }
    var isResizable: Bool { win32.isResizable }
    var isDecorated: Bool { win32.isDecorated }
    var hasFocus: Bool { win32.hasFocus }
    var enabledButtons: WindowButtons { win32.enabledButtons }
    var theme: WindowTheme { win32.theme }
    var windowsKind: WindowsWindowKind { win32.kind }
    var windowsPositioner: WindowsWindowPositioner? { win32.positioner }
    func setWindowsPositioner(_ positioner: WindowsWindowPositioner?) throws { try win32.setPositioner(positioner) }
    var isIMEEnabled: Bool { win32.isIMEEnabled }
    var windowsIMECapabilities: WindowsIMECapabilities? { isIMEEnabled ? .cursorArea : nil }
    func setMinSurfaceSize(_ size: SurfaceSize?) { win32.setMinSurfaceSize(size) }
    func setMaxSurfaceSize(_ size: SurfaceSize?) { win32.setMaxSurfaceSize(size) }
    func focus() { win32.focus() }
    func requestUserAttention(_ attention: UserAttention?) { win32.requestUserAttention(attention) }
    func setEnabled(_ enabled: Bool) { win32.setEnabled(enabled) }
    func setEnabledButtons(_ buttons: WindowButtons) { win32.setEnabledButtons(buttons) }
    func setWindowLevel(_ level: WindowLevel) { win32.setWindowLevel(level) }
    func setTransparent(_ transparent: Bool) { win32.setTransparent(transparent) }
    func setContentProtected(_ protected: Bool) throws { try win32.setContentProtected(protected) }
    func setTheme(_ theme: WindowTheme?) { win32.setTheme(theme) }
    func setSkipTaskbar(_ skip: Bool) { win32.setSkipTaskbar(skip) }
    func setUseSystemScrollSpeed(_ enabled: Bool) { win32.useSystemScrollSpeed = enabled }
    func setUndecoratedShadow(_ enabled: Bool) throws { try win32.setUndecoratedShadow(enabled) }
    func setBackdrop(_ backdrop: WindowBackdrop) throws { try win32.setBackdrop(backdrop) }
    func setCornerPreference(_ corners: WindowCorners) throws { try win32.setCornerPreference(corners) }
    func setBorderColor(_ color: WindowColor?) throws { try win32.setDWMColor(34, color) }
    func setTitleBackgroundColor(_ color: WindowColor?) throws { try win32.setDWMColor(35, color) }
    func setTitleTextColor(_ color: WindowColor?) throws { try win32.setDWMColor(36, color) }
    func setWindowIcon(_ icon: WindowImage?) throws { try win32.setIcon(icon, taskbar: false) }
    func setTaskbarIcon(_ icon: WindowImage?) throws { try win32.setIcon(icon, taskbar: true) }
    func setWindowsIcon(file path: String, forTaskbar: Bool = false) throws {
        try win32.loadIcon(file: path, taskbar: forTaskbar)
    }
    func setWindowsIcon(resource: WindowsIconResource, module: UInt? = nil, forTaskbar: Bool = false) throws {
        try win32.loadIcon(resource: resource, module: module, taskbar: forTaskbar)
    }
    func setCursorVisible(_ visible: Bool) { win32.setCursorVisible(visible) }
    func setCursorGrab(_ mode: CursorGrabMode) throws { try win32.setCursorGrab(mode) }
    func setCursorPosition(_ position: PhysicalPosition) throws { try win32.setCursorPosition(position) }
    func setCursorHitTest(_ enabled: Bool) { win32.cursorHitTest = enabled }
    func setCustomCursor(_ image: WindowImage, hotspot: PhysicalPosition) throws {
        try win32.setCustomCursor(image, hotspot: hotspot)
    }
    func dragWindow() throws { try win32.startSystemDrag(nil) }
    func dragResizeWindow(_ direction: ResizeDirection) throws { try win32.startSystemDrag(direction) }
    func showWindowMenu(at position: PhysicalPosition) { win32.showWindowMenu(at: position) }
    func resetDeadKeys() { win32.resetDeadKeys() }
    /// Runs synchronously when Windows proposes a surface resize after a DPI change.
    func setWindowsDPISizePolicy(_ policy: (@MainActor (WindowsDPIChange) -> PhysicalSize?)?) {
        win32.dpiSizePolicy = policy.map { handler in
            { change in MainActor.assumeIsolated { handler(change) } }
        }
    }
    func setBorderlessFullscreen(on monitor: Monitor? = nil) throws { try win32.setBorderlessFullscreen(on: monitor) }
    func setExclusiveFullscreen(_ mode: WindowsVideoMode) throws { try win32.setExclusiveFullscreen(mode) }
    var exclusiveVideoMode: WindowsVideoMode? { win32.exclusiveVideoMode }
}

func win32Image(_ image: WindowImage, hotspot: PhysicalPosition?) throws -> HICON {
    guard let width = LONG(exactly: image.size.width), let height = LONG(exactly: image.size.height),
          hotspot.map({ $0.x >= 0 && $0.y >= 0 && $0.x < width && $0.y < height }) ?? true else {
        throw MadoError.operationUnavailable("Invalid icon size or cursor hotspot")
    }
    var bitmap = BITMAPINFO()
    bitmap.bmiHeader.biSize = DWORD(MemoryLayout<BITMAPINFOHEADER>.size)
    bitmap.bmiHeader.biWidth = width
    bitmap.bmiHeader.biHeight = -height
    bitmap.bmiHeader.biPlanes = 1
    bitmap.bmiHeader.biBitCount = 32
    var pixels: UnsafeMutableRawPointer?
    guard let color = CreateDIBSection(nil, &bitmap, UINT(DIB_RGB_COLORS), &pixels, nil, 0) else {
        throw win32Error("CreateDIBSection")
    }
    defer { DeleteObject(color) }
    guard let pixels else { throw win32Error("CreateDIBSection") }
    let destination = pixels.assumingMemoryBound(to: UInt8.self)
    for offset in stride(from: 0, to: image.rgba.count, by: 4) {
        let alpha = UInt16(image.rgba[offset + 3])
        destination[offset] = UInt8(UInt16(image.rgba[offset + 2]) * alpha / 255)
        destination[offset + 1] = UInt8(UInt16(image.rgba[offset + 1]) * alpha / 255)
        destination[offset + 2] = UInt8(UInt16(image.rgba[offset]) * alpha / 255)
        destination[offset + 3] = UInt8(alpha)
    }
    let maskStride = (Int(width) + 15) / 16 * 2
    let maskBytes = [UInt8](repeating: 0, count: maskStride * Int(height))
    guard let mask = CreateBitmap(width, height, 1, 1, maskBytes) else { throw win32Error("CreateBitmap") }
    defer { DeleteObject(mask) }
    var info = ICONINFO(fIcon: WindowsBool(hotspot == nil), xHotspot: DWORD(clamping: hotspot?.x ?? 0),
                        yHotspot: DWORD(clamping: hotspot?.y ?? 0), hbmMask: mask, hbmColor: color)
    guard let icon = CreateIconIndirect(&info) else { throw win32Error("CreateIconIndirect") }
    return icon
}
#endif
