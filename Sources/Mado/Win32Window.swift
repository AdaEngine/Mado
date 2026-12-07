#if os(Windows)
import CWindows
import WinSDK

final class Win32WindowReference {
    weak var window: Win32Window?
    init(_ window: Win32Window) { self.window = window }
}

// Shared by windows created on one Win32 message thread.
final class Win32WindowContext {
    weak var clipOwner: Win32Window?
    var exclusiveDisplays: Set<String> = []
    var modalOwners: [UInt: (count: Int, restoreEnabled: Bool)] = [:]
    var anchoredPopups: [UInt: Win32WindowReference] = [:]
    var windows: [UInt: Win32WindowReference] = [:]
    let keyboard = Win32Keyboard()
}

let madoWindowProcedure: WNDPROC = { hwnd, message, wParam, lParam in
    guard let hwnd else { return 0 }
    if message == UINT(WM_NCCREATE),
       let creation = UnsafePointer<CREATESTRUCTW>(bitPattern: Int(truncatingIfNeeded: lParam)),
       let context = creation.pointee.lpCreateParams {
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, LONG_PTR(Int(bitPattern: context)))
    }
    let userData = GetWindowLongPtrW(hwnd, GWLP_USERDATA)
    if let context = UnsafeRawPointer(bitPattern: Int(truncatingIfNeeded: userData)) {
        let reference = Unmanaged<Win32Window>.fromOpaque(context)
        let window = reference.takeUnretainedValue()
        // Win32 invokes the procedure on the thread that owns the window.
        let result = window.handleMessage(hwnd, message, wParam, lParam)
        if message == UINT(WM_NCDESTROY) { SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0) }
        if let result { return result }
    }
    return DefWindowProcW(hwnd, message, wParam, lParam)
}

final class Win32Window {
    private let context: Win32WindowContext
    private var attributes: WindowAttributes
    private let events: (WindowEvent) -> Void
    private lazy var ime = Win32IME(events: events)
    private var hwnd: HWND?
    private var lastSize: PhysicalSize?
    private var lastPosition: PhysicalPosition?
    private var lastDPI: UINT = 96
    private var fullscreenPlacement: WINDOWPLACEMENT?
    private var pendingMaximization: Bool?
    private var pointerInside = false
    private var pressedButtons: Set<MouseButton> = []
    private var fingers: [UINT: TouchEvent] = [:]
    private var modifiers: Modifiers = []
    private var modifierKeys: ModifierKeys = []
    private var preparedKey: (message: UINT, key: WPARAM, parameter: LPARAM, event: KeyEvent)?
    private var heldKeys: [PhysicalKey: KeyEvent] = [:]
    private var highSurrogate: UInt16?
    private var cursor: CursorIcon? = .arrow
    private var customCursor: HCURSOR?
    private var windowIcon: HICON?
    private var taskbarIcon: HICON?
    private var cursorVisible = true
    private var cursorGrab: CursorGrabMode = .none
    private var lockedCursorPosition: POINT?
    private var restoredDisplayMode: DEVMODEW?
    private(set) var exclusiveVideoMode: WindowsVideoMode?
    private var lastTheme: WindowTheme = .light
    private var lastOccluded = false
    private var dropTarget: Win32DropTarget?
    var cursorHitTest = true { didSet { refreshExtendedStyle() } }
    var useSystemScrollSpeed = false
    private var undecoratedShadow = false
    private var disabledOwner: HWND?
    private var pens: [UINT: PenEvent] = [:]
    var dpiSizePolicy: ((WindowsDPIChange) -> PhysicalSize?)?

    init(context: Win32WindowContext, attributes: WindowAttributes, events: @escaping (WindowEvent) -> Void) {
        self.context = context
        self.attributes = attributes
        self.events = events
        if attributes.isMaximized { self.pendingMaximization = true }
    }

    func create(className: String, module: HINSTANCE, oleAvailable: Bool) throws {
        if attributes.windows.isChild && attributes.windows.owner == nil {
            throw MadoError.operationUnavailable("A child window requires a parent HWND")
        }
        if positioner != nil && (kind != .popup || attributes.windows.owner == nil || attributes.windows.isChild) {
            throw MadoError.operationUnavailable("Anchored placement requires an owned popup window")
        }
        if attributes.windows.modal {
            guard !attributes.windows.isChild, let owner = attributes.windows.owner.flatMap({ HWND(bitPattern: $0) }),
                  GetWindowThreadProcessId(owner, nil) == GetCurrentThreadId() else {
                throw MadoError.operationUnavailable("A modal window requires an owner on this window thread")
            }
        }
        let style = windowStyle
        let parent = attributes.windows.owner.flatMap { HWND(bitPattern: $0) }
        var start = attributes.position.map { POINT(x: $0.x, y: $0.y) }
        if attributes.windows.isChild, let parent {
            if var point = start {
                guard ScreenToClient(parent, &point) else { throw win32Error("ScreenToClient for child window") }
                start = point
            } else { start = POINT() }
        }
        let defaultPosition = LONG.min
        let window = withWideString(className) { name in
            withWideString(attributes.title) { title in
                CreateWindowExW(
                    extendedStyle, name, title, style,
                    start?.x ?? defaultPosition, start?.y ?? defaultPosition, 800, 600,
                    parent,
                    attributes.windows.menu.flatMap { HMENU(bitPattern: $0) },
                    module, Unmanaged.passUnretained(self).toOpaque()
                )
            }
        }
        guard let window else { throw win32Error("CreateWindowExW") }
        hwnd = window
        context.windows[UInt(bitPattern: window)] = Win32WindowReference(self)
        if oleAvailable && attributes.windows.acceptFileDrops {
            let target = Win32DropTarget(window: window, emit: events)
            if target.register() {
                dropTarget = target
                DragAcceptFiles(window, false)
            }
        }
        applyWindowOptions()
        ImmAssociateContextEx(window, nil, 0)
        let dpi = GetDpiForWindow(window)
        lastDPI = dpi == 0 ? 96 : dpi
        requestSurfaceSize(attributes.surfaceSize)
        if let positioner {
            do { try setPositioner(positioner) }
            catch { destroy(); throw error }
        }
        if attributes.isFullscreen { setFullscreen(true) }
        if attributes.isVisible { setVisible(true) }
        publishGeometry(window)
    }

    var nativeHandle: NativeWindowHandle? { hwnd.map { .win32(UnsafeMutableRawPointer($0)) } }

    var surfaceSize: PhysicalSize {
        var bounds = RECT()
        if let hwnd { _ = GetClientRect(hwnd, &bounds) }
        return PhysicalSize(
            width: UInt32(clamping: Int64(bounds.right) - Int64(bounds.left)),
            height: UInt32(clamping: Int64(bounds.bottom) - Int64(bounds.top))
        )
    }

    var outerPosition: PhysicalPosition {
        var bounds = RECT()
        if let hwnd { _ = GetWindowRect(hwnd, &bounds) }
        return PhysicalPosition(x: bounds.left, y: bounds.top)
    }

    var scaleFactor: Double { Double(lastDPI) / 96 }
    var isVisible: Bool { hwnd.map { IsWindowVisible($0) } ?? false }
    var isMaximized: Bool { hwnd.map { IsZoomed($0) } ?? false }
    var isMinimized: Bool { hwnd.map { IsIconic($0) } ?? false }
    var isFullscreen: Bool { fullscreenPlacement != nil }
    var currentMonitor: Monitor? {
        guard let hwnd, let handle = MonitorFromWindow(hwnd, DWORD(MONITOR_DEFAULTTONEAREST)) else { return nil }
        return win32Monitor(handle)
    }

    private var windowStyle: DWORD {
        let clipping = DWORD(WS_CLIPSIBLINGS | (attributes.windows.clipChildren ? WS_CLIPCHILDREN : 0))
        if isFullscreen { return WS_POPUP | clipping }
        if attributes.windows.isChild { return DWORD(WS_CHILD) | clipping }
        if kind == .popup && !attributes.hasDecorations { return WS_POPUP | clipping }
        var style = attributes.hasDecorations
            ? DWORD(WS_OVERLAPPEDWINDOW)
            : WS_POPUP | DWORD(WS_SYSMENU | WS_MINIMIZEBOX | WS_THICKFRAME | WS_MAXIMIZEBOX)
        if !attributes.isResizable { style &= ~DWORD(WS_THICKFRAME | WS_MAXIMIZEBOX) }
        if !enabledButtons.contains(.minimize) { style &= ~DWORD(WS_MINIMIZEBOX) }
        if !enabledButtons.contains(.maximize) { style &= ~DWORD(WS_MAXIMIZEBOX) }
        if kind == .popup || kind == .dialog { style |= WS_POPUP }
        return style | clipping
    }

    func setTitle(_ title: String) {
        attributes.title = title
        guard let hwnd else { return }
        withWideString(title) { _ = SetWindowTextW(hwnd, $0) }
    }

    func setIMEEnabled(_ enabled: Bool) throws {
        guard let hwnd else { throw MadoError.operationUnavailable("IME on a closed window") }
        try ime.setEnabled(enabled, on: hwnd)
    }

    func setIMECursorArea(position: PhysicalPosition, size: PhysicalSize) throws {
        guard let hwnd else { throw MadoError.operationUnavailable("IME cursor area on a closed window") }
        ime.setCursorArea(position: position, size: size, on: hwnd)
    }

    func setVisible(_ visible: Bool) {
        guard let hwnd else { return }
        guard visible else {
            ShowWindow(hwnd, SW_HIDE)
            releaseModalOwner()
            return
        }
        holdModalOwner()
        if let maximized = pendingMaximization, !isFullscreen {
            pendingMaximization = nil
            ShowWindow(hwnd, maximized ? SW_SHOWMAXIMIZED : SW_RESTORE)
        } else {
            ShowWindow(hwnd, attributes.windows.activate ? SW_SHOW : SW_SHOWNOACTIVATE)
        }
    }

    func setResizable(_ resizable: Bool) {
        guard attributes.isResizable != resizable else { return }
        attributes.isResizable = resizable
        if !isFullscreen { refreshStyle() }
    }

    func setDecorations(_ decorated: Bool) {
        guard attributes.hasDecorations != decorated else { return }
        attributes.hasDecorations = decorated
        if !isFullscreen { refreshStyle() }
        if undecoratedShadow { try? updateFrame() }
    }

    func setMaximized(_ maximized: Bool) {
        guard let hwnd else { return }
        guard !isFullscreen && isVisible else {
            pendingMaximization = maximized
            return
        }
        pendingMaximization = nil
        ShowWindow(hwnd, maximized ? SW_MAXIMIZE : SW_RESTORE)
    }

    func setMinimized(_ minimized: Bool) {
        guard let hwnd, isVisible else { return }
        ShowWindow(hwnd, minimized ? SW_MINIMIZE : SW_RESTORE)
    }

    func setFullscreen(_ fullscreen: Bool) {
        guard let hwnd, !attributes.windows.isChild, fullscreen != isFullscreen else { return }
        if fullscreen {
            if let monitor = MonitorFromWindow(hwnd, DWORD(MONITOR_DEFAULTTONEAREST)) {
                try? enterFullscreen(hwnd, monitor: monitor)
            }
        } else if var placement = fullscreenPlacement {
            do { try restoreDisplayMode() } catch { return }
            fullscreenPlacement = nil
            setWindowStyle(hwnd)
            // Preserve a visibility change made while fullscreen.
            if !isVisible { placement.showCmd = UINT(SW_HIDE) }
            if isVisible && placement.showCmd == UINT(SW_HIDE) { placement.showCmd = UINT(SW_SHOWNORMAL) }
            SetWindowPlacement(hwnd, &placement)
            SetWindowPos(
                hwnd, nil, 0, 0, 0, 0,
                UINT(SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED)
            )
            if isVisible, let maximized = pendingMaximization { setMaximized(maximized) }
        }
    }

    func setCursor(_ icon: CursorIcon?) {
        if let icon {
            cursor = icon
            if let previous = customCursor {
                customCursor = nil
                if GetCursor() == previous { applyCursor() }
                DestroyCursor(previous)
            }
        }
        cursorVisible = icon != nil
        if pointerInside { applyCursor() }
    }

    func setOuterPosition(_ position: PhysicalPosition) {
        guard let hwnd, !isFullscreen else { return }
        var point = POINT(x: position.x, y: position.y)
        if attributes.windows.isChild, let parent = GetParent(hwnd), !ScreenToClient(parent, &point) { return }
        SetWindowPos(hwnd, nil, point.x, point.y, 0, 0, UINT(SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE))
    }

    func requestSurfaceSize(_ size: SurfaceSize) {
        guard let hwnd, !isFullscreen else { return }
        let bounds = windowBounds(for: .physical(constrained(size.physical(at: scaleFactor))))
        SetWindowPos(
            hwnd, nil, 0, 0, bounds.width, bounds.height,
            UINT(SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE)
        )
    }

    func requestRedraw() {
        guard let hwnd else { return }
        InvalidateRect(hwnd, nil, false)
    }

    func requestClose() {
        guard let hwnd else { return }
        PostMessageW(hwnd, UINT(WM_CLOSE), 0, 0)
    }

    func destroy() {
        guard let hwnd else { return }
        try? restoreDisplayMode()
        releaseCursorClip()
        DestroyWindow(hwnd)
    }

    func handleMessage(_ window: HWND, _ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT? {
        switch message {
        case UINT(WM_MOUSEACTIVATE) where !attributes.windows.activate && !attributes.windows.isChild:
            return LRESULT(MA_NOACTIVATE)
        case UINT(WM_CLOSE):
            events(.closeRequested)
            return 0
        case UINT(WM_DESTROY):
            if attributes.windows.menu != nil && !attributes.windows.isChild { SetMenu(window, nil) }
            dropTarget?.close()
            dropTarget = nil
            releaseModalOwner()
        case UINT(WM_NCDESTROY):
            if hwnd != nil {
                context.anchoredPopups.removeValue(forKey: UInt(bitPattern: window))
                context.windows.removeValue(forKey: UInt(bitPattern: window))
                try? restoreDisplayMode()
                releaseCursorClip()
                releaseImages()
                hwnd = nil
                events(.destroyed)
            }
        case UINT(WM_SIZE), UINT(WM_MOVE):
            if hwnd != nil {
                publishGeometry(window)
                try? updateCursorClip()
                let occluded = IsIconic(window) || !IsWindowVisible(window)
                if lastOccluded != occluded { lastOccluded = occluded; events(.occluded(occluded)) }
                if message == UINT(WM_MOVE) {
                    let children = context.anchoredPopups.values.compactMap(\.window)
                        .filter { $0.attributes.windows.owner == UInt(bitPattern: window) }
                    for child in children { try? child.repositionPopup() }
                }
            }
        case UINT(WM_GETMINMAXINFO):
            if !isFullscreen, let info = UnsafeMutablePointer<MINMAXINFO>(bitPattern: Int(truncatingIfNeeded: lParam)) {
                applySizeLimits(info)
                return 0
            }
        case UINT(WM_DPICHANGED):
            let oldScale = scaleFactor
            lastDPI = max(UINT(wParam & 0xFFFF), 1)
            events(.scaleFactorChanged(scaleFactor))
            if let suggested = UnsafePointer<RECT>(bitPattern: Int(truncatingIfNeeded: lParam)) {
                let bounds = suggested.pointee
                let width = bounds.right - bounds.left
                let height = bounds.bottom - bounds.top
                let resize = dpiSizePolicy.flatMap { policy -> (width: LONG, height: LONG)? in
                    guard !isFullscreen else { return nil }
                    let frame = windowBounds(for: .physical(PhysicalSize(width: 0, height: 0)))
                    let change = WindowsDPIChange(oldScaleFactor: oldScale, newScaleFactor: scaleFactor,
                        suggestedSurfaceSize: PhysicalSize(width: UInt32(clamping: width - frame.width),
                                                           height: UInt32(clamping: height - frame.height)))
                    return policy(change).map { windowBounds(for: .physical($0)) }
                }
                guard hwnd == window else { return 0 }
                SetWindowPos(
                    window, nil, bounds.left, bounds.top, resize?.width ?? width,
                    resize?.height ?? height, UINT(SWP_NOZORDER | SWP_NOACTIVATE)
                )
                try? updateCursorClip()
            }
            return 0
        case UINT(WM_PAINT):
            var paint = PAINTSTRUCT()
            _ = BeginPaint(window, &paint)
            EndPaint(window, &paint)
            events(.redrawRequested)
            return 0
        case UINT(WM_SETFOCUS):
            try? updateCursorClip()
            events(.focused(true))
            updateModifiers(currentModifiers())
            pressHeldKeys()
            ime.applyCursorArea(on: window)
        case UINT(WM_KILLFOCUS):
            releaseCursorClip()
            releaseHeldKeys()
            updateModifiers([])
            highSurrogate = nil
            ime.cancelComposition()
            events(.focused(false))
        case UINT(WM_SHOWWINDOW):
            let occluded = wParam == 0 || IsIconic(window)
            if lastOccluded != occluded { lastOccluded = occluded; events(.occluded(occluded)) }
            if wParam == 0 { releaseCursorClip(); releaseModalOwner() }
            else { holdModalOwner() }
        case UINT(WM_KEYDOWN), UINT(WM_SYSKEYDOWN), UINT(WM_KEYUP), UINT(WM_SYSKEYUP):
            keyboard(message, wParam, lParam)
        case UINT(WM_INPUTLANGCHANGE):
            context.keyboard.resetDeadKey()
            context.keyboard.warmCurrentLayout()
        case UINT(WM_CHAR):
            insertText(UInt16(truncatingIfNeeded: wParam))
            return 0
        case UINT(WM_UNICHAR):
            if wParam == WPARAM(UNICODE_NOCHAR) { return 1 }
            highSurrogate = nil
            if let value = UInt32(exactly: wParam), let scalar = Unicode.Scalar(value),
               scalar.properties.generalCategory != .control { events(.textInput(String(scalar))) }
            return 0
        case UINT(WM_IME_SETCONTEXT) where ime.isEnabled:
            return DefWindowProcW(window, message, wParam, lParam & ~LPARAM(ISC_SHOWUICOMPOSITIONWINDOW))
        case UINT(WM_IME_STARTCOMPOSITION) where ime.isEnabled:
            ime.startComposition(on: window)
        case UINT(WM_IME_COMPOSITION) where ime.isEnabled:
            ime.compositionChanged(on: window, flags: DWORD(truncatingIfNeeded: lParam))
            return 0
        case UINT(WM_IME_ENDCOMPOSITION) where ime.isEnabled:
            ime.endComposition(on: window)
        case UINT(WM_POINTERDOWN), UINT(WM_POINTERUPDATE), UINT(WM_POINTERUP), UINT(WM_POINTERCAPTURECHANGED),
             UINT(WM_POINTERENTER), UINT(WM_POINTERLEAVE):
            if handlePen(window, message, wParam) { return 0 }
            if handleTouch(window, message, wParam) { return 0 }
        case UINT(WM_MOUSEMOVE):
            if isCompatibilityTouchMouse { return 0 }
            let point = mousePosition(lParam)
            if !pointerInside {
                var tracking = TRACKMOUSEEVENT()
                tracking.cbSize = DWORD(MemoryLayout<TRACKMOUSEEVENT>.size)
                tracking.dwFlags = DWORD(TME_LEAVE)
                tracking.hwndTrack = window
                if TrackMouseEvent(&tracking) {
                    pointerInside = true
                    events(.pointerEntered(point))
                }
            }
            events(.pointerMoved(point))
        case UINT(WM_MOUSELEAVE):
            pointerInside = false
            events(.pointerLeft)
        case UINT(WM_CAPTURECHANGED), UINT(WM_CANCELMODE):
            if !pressedButtons.isEmpty {
                pressedButtons.removeAll()
                events(.pointerCaptureLost)
            }
        case UINT(WM_LBUTTONDOWN), UINT(WM_LBUTTONUP), UINT(WM_RBUTTONDOWN), UINT(WM_RBUTTONUP),
             UINT(WM_MBUTTONDOWN), UINT(WM_MBUTTONUP), UINT(WM_XBUTTONDOWN), UINT(WM_XBUTTONUP):
            if isCompatibilityTouchMouse { return 0 }
            return pointerButton(window, message, wParam, lParam)
        case UINT(WM_MOUSEWHEEL), UINT(WM_MOUSEHWHEEL):
            wheel(window, message, wParam, lParam)
            return 0
        case UINT(WM_SETCURSOR) where UInt16(truncatingIfNeeded: lParam) == UInt16(HTCLIENT):
            applyCursor()
            return 1
        case UINT(WM_DROPFILES):
            receiveFiles(wParam)
            return 0
        case UINT(WM_NCHITTEST) where !cursorHitTest:
            return LRESULT(HTTRANSPARENT)
        case UINT(WM_ERASEBKGND) where attributes.windows.transparent:
            return 1
        case UINT(WM_SETTINGCHANGE), UINT(WM_THEMECHANGED):
            applyTheme()
        default:
            break
        }
        return nil
    }

    private func windowBounds(for size: SurfaceSize) -> (width: LONG, height: LONG) {
        let size = size.physical(at: scaleFactor)
        // Leave headroom for the non-client area added by AdjustWindowRectExForDpi.
        let limit = LONG.max / 2
        var bounds = RECT(left: 0, top: 0, right: min(LONG(clamping: size.width), limit),
                          bottom: min(LONG(clamping: size.height), limit))
        _ = AdjustWindowRectExForDpi(&bounds, windowStyle, attributes.windows.menu != nil && !attributes.windows.isChild,
                                    extendedStyle, lastDPI)
        return (bounds.right - bounds.left, bounds.bottom - bounds.top)
    }

    private func setWindowStyle(_ hwnd: HWND) {
        var stateMask = WS_VISIBLE | WS_DISABLED
        if !isFullscreen { stateMask |= WS_MINIMIZE | WS_MAXIMIZE }
        let preserved = DWORD(truncatingIfNeeded: GetWindowLongPtrW(hwnd, GWL_STYLE))
            & DWORD(bitPattern: stateMask)
        SetWindowLongPtrW(hwnd, GWL_STYLE, LONG_PTR(Int32(bitPattern: windowStyle | preserved)))
    }

    private func refreshStyle() {
        guard let hwnd else { return }
        let previousSize = surfaceSize
        setWindowStyle(hwnd)
        var flags = UINT(SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED)
        if isMinimized || isMaximized { flags |= UINT(SWP_NOSIZE) }
        let bounds = windowBounds(for: .physical(previousSize))
        SetWindowPos(hwnd, nil, 0, 0, bounds.width, bounds.height, flags)
    }

    private func publishGeometry(_ hwnd: HWND) {
        let size = surfaceSize
        if !IsIconic(hwnd) && lastSize != size {
            lastSize = size
            events(.surfaceResized(size))
        }
        let position = outerPosition
        if !IsIconic(hwnd) && lastPosition != position {
            lastPosition = position
            events(.moved(position))
        }
    }

    private func applySizeLimits(_ info: UnsafeMutablePointer<MINMAXINFO>) {
        if let minimum = attributes.minSurfaceSize {
            let bounds = windowBounds(for: minimum)
            info.pointee.ptMinTrackSize = POINT(x: bounds.width, y: bounds.height)
        }
        if let maximum = attributes.maxSurfaceSize {
            let bounds = windowBounds(for: maximum)
            info.pointee.ptMaxTrackSize = POINT(
                x: max(bounds.width, info.pointee.ptMinTrackSize.x),
                y: max(bounds.height, info.pointee.ptMinTrackSize.y)
            )
        }
    }

    private func constrained(_ size: PhysicalSize) -> PhysicalSize {
        let minimum = attributes.minSurfaceSize?.physical(at: scaleFactor) ?? PhysicalSize(width: 0, height: 0)
        let maximum = attributes.maxSurfaceSize?.physical(at: scaleFactor) ?? PhysicalSize(width: .max, height: .max)
        return PhysicalSize(width: max(minimum.width, min(size.width, maximum.width)),
                            height: max(minimum.height, min(size.height, maximum.height)))
    }

    private func enforceSizeLimits() {
        guard !isMaximized, !isMinimized, !isFullscreen else { return }
        let size = surfaceSize
        let next = constrained(size)
        if size != next { requestSurfaceSize(.physical(next)) }
    }

    private func currentModifiers() -> Modifiers {
        var state: Modifiers = []
        if GetKeyState(VK_SHIFT) < 0 { state.insert(.shift) }
        if GetKeyState(VK_CONTROL) < 0 { state.insert(.control) }
        if GetKeyState(VK_MENU) < 0 { state.insert(.alt) }
        if GetKeyState(VK_LWIN) < 0 || GetKeyState(VK_RWIN) < 0 { state.insert(.system) }
        if GetKeyState(VK_CAPITAL) & 1 != 0 { state.insert(.capsLock) }
        return state
    }

    private func updateModifiers(_ state: Modifiers) {
        guard modifiers != state else { return }
        modifiers = state
        events(.modifiersChanged(state))
    }

    func prepareKeyboard(_ message: MSG) {
        switch message.message {
        case UINT(WM_KEYDOWN), UINT(WM_KEYUP), UINT(WM_SYSKEYDOWN), UINT(WM_SYSKEYUP):
            let event = context.keyboard.event(message: message.message, virtualKey: UInt32(truncatingIfNeeded: message.wParam),
                                               lParam: message.lParam, modifiers: currentModifiers())
            preparedKey = (message.message, message.wParam, message.lParam, event)
        default: break
        }
    }

    func clearKeyboardPreparation() { preparedKey = nil }

    private func keyboard(_ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) {
        let event: KeyEvent
        if let preparedKey, preparedKey.message == message, preparedKey.key == wParam, preparedKey.parameter == lParam {
            event = preparedKey.event
            self.preparedKey = nil
        } else {
            event = context.keyboard.event(message: message, virtualKey: UInt32(truncatingIfNeeded: wParam),
                                           lParam: lParam, modifiers: currentModifiers())
        }
        updateModifiers(event.modifiers)
        updateModifierKeys(event.modifierKeys)
        heldKeys[event.physicalKey] = event.state == .pressed ? event : nil
        events(.keyboardInput(event))
    }

    private func updateModifierKeys(_ next: ModifierKeys) {
        if modifierKeys != next { modifierKeys = next; events(.modifierKeysChanged(next)) }
    }

    private func pressHeldKeys() {
        var state = [BYTE](repeating: 0, count: 256)
        GetKeyboardState(&state)
        updateModifierKeys(win32ModifierKeys(state))
        let aliases: Set<Int32> = [VK_SHIFT, VK_CONTROL, VK_MENU]
        for key in Int32(8)...Int32(254) where !aliases.contains(key) && GetAsyncKeyState(key) < 0 {
            let keyEvent = context.keyboard.event(message: UINT(WM_KEYUP), virtualKey: UInt32(key),
                                                  lParam: 0, modifiers: modifiers)
            guard case .code = keyEvent.physicalKey, heldKeys[keyEvent.physicalKey] == nil else { continue }
            let press = syntheticKey(keyEvent, state: .pressed)
            heldKeys[press.physicalKey] = press
            events(.keyboardInput(press))
        }
    }

    private func releaseHeldKeys() {
        for event in heldKeys.values.sorted(by: { $0.scanCode < $1.scanCode }) {
            events(.keyboardInput(syntheticKey(event, state: .released)))
        }
        heldKeys.removeAll()
        updateModifierKeys([])
    }

    private func syntheticKey(_ event: KeyEvent, state: ElementState) -> KeyEvent {
        KeyEvent(nativeKeyCode: event.nativeKeyCode, scanCode: event.scanCode, state: state, isRepeat: false,
                 modifiers: state == .pressed ? event.modifiers : [], code: event.code, location: event.location,
                 physicalKey: event.physicalKey, logicalKey: event.logicalKey, keyWithoutModifiers: event.keyWithoutModifiers,
                 modifierKeys: state == .pressed ? event.modifierKeys : [], isSynthetic: true)
    }

    private func insertText(_ unit: UInt16) {
        switch unit {
        case 0x08:
            highSurrogate = nil
            events(.textInput("\u{8}"))
        case 0xD800...0xDBFF:
            highSurrogate = unit
        case 0xDC00...0xDFFF:
            if let highSurrogate {
                events(.textInput(String(decoding: [highSurrogate, unit], as: UTF16.self)))
            }
            highSurrogate = nil
        default:
            highSurrogate = nil
            if let scalar = Unicode.Scalar(unit), scalar.value >= 32 && scalar.value != 127 {
                events(.textInput(String(scalar)))
            }
        }
    }

    private func applyCursor() {
        guard cursorVisible else {
            SetCursor(nil)
            return
        }
        if let customCursor { SetCursor(customCursor); return }
        guard let cursor else { return }
        let resourceID: UInt16 = switch cursor {
        case .arrow: 32512
        case .text: 32513
        case .crosshair: 32515
        case .pointingHand: 32649
        case .wait: 32514
        case .move: 32646
        case .notAllowed: 32648
        case .resizeHorizontal: 32644
        case .resizeVertical: 32645
        }
        SetCursor(LoadCursorW(nil, win32Resource(resourceID)))
    }

    private func mousePosition(_ packed: LPARAM) -> PhysicalPosition {
        PhysicalPosition(x: signedWord(packed), y: signedWord(packed >> 16))
    }

    private var isCompatibilityTouchMouse: Bool {
        // Windows tags mouse messages synthesized from touch with the pen signature and touch bit.
        let extra = UInt32(truncatingIfNeeded: GetMessageExtraInfo())
        return extra & 0xFFFF_FF80 == 0xFF51_5780
    }

    private func handlePen(_ hwnd: HWND, _ message: UINT, _ wParam: WPARAM) -> Bool {
        let id = UINT(UInt16(truncatingIfNeeded: wParam))
        if message == UINT(WM_POINTERCAPTURECHANGED) || message == UINT(WM_POINTERLEAVE) {
            guard let previous = pens.removeValue(forKey: id) else { return false }
            let phase: PenPhase = message == UINT(WM_POINTERLEAVE) ? .left : .canceled
            events(.pen(PenEvent(id: id, phase: phase, position: previous.position, pressure: nil,
                                 tiltX: nil, tiltY: nil, rotation: nil, barrelButton: false, eraser: previous.eraser)))
            return true
        }
        var info = POINTER_PEN_INFO()
        guard GetPointerPenInfo(id, &info) else { return false }
        var point = info.pointerInfo.ptPixelLocation
        guard ScreenToClient(hwnd, &point) else { return false }
        let phase: PenPhase
        if info.pointerInfo.pointerFlags & UINT(POINTER_FLAG_CANCELED) != 0 { phase = .canceled }
        else {
            phase = switch message {
            case UINT(WM_POINTERENTER): .entered
            case UINT(WM_POINTERDOWN): .pressed
            case UINT(WM_POINTERUP): .released
            default: .moved
            }
        }
        let mask = info.penMask
        let flags = info.penFlags
        let event = PenEvent(id: id, phase: phase, position: PhysicalPosition(x: point.x, y: point.y),
                             pressure: mask & UINT(PEN_MASK_PRESSURE) != 0 ? Double(info.pressure) / 1024 : nil,
                             tiltX: mask & UINT(PEN_MASK_TILT_X) != 0 ? info.tiltX : nil,
                             tiltY: mask & UINT(PEN_MASK_TILT_Y) != 0 ? info.tiltY : nil,
                             rotation: mask & UINT(PEN_MASK_ROTATION) != 0 ? info.rotation : nil,
                             barrelButton: flags & UINT(PEN_FLAG_BARREL) != 0,
                             eraser: flags & UINT(PEN_FLAG_ERASER | PEN_FLAG_INVERTED) != 0)
        pens[id] = phase == .canceled ? nil : event
        events(.pen(event))
        return true
    }

    private func handleTouch(_ window: HWND, _ message: UINT, _ wParam: WPARAM) -> Bool {
        let id = UINT(wParam & 0xFFFF)
        if message == UINT(WM_POINTERCAPTURECHANGED) {
            guard let finger = fingers.removeValue(forKey: id) else { return false }
            events(.touch(TouchEvent(id: finger.id, phase: .cancelled, position: finger.position, pressure: finger.pressure)))
            return true
        }
        var touch = POINTER_TOUCH_INFO()
        guard GetPointerTouchInfo(id, &touch) else { return false }
        var position = touch.pointerInfo.ptPixelLocation
        ScreenToClient(window, &position)
        let phase: TouchPhase
        if touch.pointerInfo.pointerFlags & UINT32(POINTER_FLAG_CANCELED) != 0 {
            phase = .cancelled
        } else {
            phase = switch message {
            case UINT(WM_POINTERDOWN): .started
            case UINT(WM_POINTERUP): .ended
            default: .moved
            }
        }
        if phase != .started && fingers[id] == nil { return true }
        let pressure = touch.touchMask & UINT32(TOUCH_MASK_PRESSURE) != 0
            ? min(Double(touch.pressure) / 1024, 1) : nil
        let event = TouchEvent(id: UInt64(id), phase: phase,
                               position: PhysicalPosition(x: position.x, y: position.y), pressure: pressure)
        if phase == .ended || phase == .cancelled { fingers.removeValue(forKey: id) } else { fingers[id] = event }
        events(.touch(event))
        return true
    }

    private func signedWord(_ value: some BinaryInteger) -> Int32 {
        Int32(Int16(bitPattern: UInt16(truncatingIfNeeded: value)))
    }

    private func pointerButton(_ hwnd: HWND, _ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
        let button: MouseButton
        let pressed: Bool
        switch message {
        case UINT(WM_LBUTTONDOWN), UINT(WM_LBUTTONUP):
            button = .left
            pressed = message == UINT(WM_LBUTTONDOWN)
        case UINT(WM_RBUTTONDOWN), UINT(WM_RBUTTONUP):
            button = .right
            pressed = message == UINT(WM_RBUTTONDOWN)
        case UINT(WM_MBUTTONDOWN), UINT(WM_MBUTTONUP):
            button = .middle
            pressed = message == UINT(WM_MBUTTONDOWN)
        default:
            button = (wParam >> 16) == WPARAM(XBUTTON1) ? .back : .forward
            pressed = message == UINT(WM_XBUTTONDOWN)
        }
        if pressed {
            if pressedButtons.isEmpty { SetCapture(hwnd) }
            pressedButtons.insert(button)
        } else {
            pressedButtons.remove(button)
            if pressedButtons.isEmpty && GetCapture() == hwnd { ReleaseCapture() }
        }
        events(.pointerButton(button: button, state: pressed ? .pressed : .released, position: mousePosition(lParam)))
        return message == UINT(WM_XBUTTONDOWN) || message == UINT(WM_XBUTTONUP) ? 1 : 0
    }

    private func wheel(_ hwnd: HWND, _ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) {
        let position = mousePosition(lParam)
        var point = POINT(x: position.x, y: position.y)
        _ = ScreenToClient(hwnd, &point)
        let steps = Double(signedWord(wParam >> 16)) / Double(WHEEL_DELTA)
        let horizontal = message == UINT(WM_MOUSEHWHEEL)
        var speed: UINT = 1
        if useSystemScrollSpeed {
            SystemParametersInfoW(UINT(horizontal ? SPI_GETWHEELSCROLLCHARS : SPI_GETWHEELSCROLLLINES), 0, &speed, 0)
        }
        let amount = steps * (speed == UINT.max ? 1 : Double(speed))
        let delta: MouseScrollDelta = horizontal ? .lines(x: amount, y: 0) : .lines(x: 0, y: amount)
        events(.mouseWheel(delta, position: PhysicalPosition(x: point.x, y: point.y)))
    }

    private func receiveFiles(_ wParam: WPARAM) {
        guard let drop = HDROP(bitPattern: UInt(truncatingIfNeeded: wParam)) else { return }
        defer { DragFinish(drop) }
        let files = win32FilePaths(drop)
        if !files.isEmpty { events(.filesDropped(files)) }
    }

    func setDropPolicy(_ policy: ((WindowsDragUpdate) -> WindowsDropResponse?)?,
                       receive: ((WindowsDrop) -> Bool)?) {
        dropTarget?.policy = policy
        dropTarget?.receiver = receive
    }
}

extension Win32Window {
    var title: String {
        guard let hwnd else { return attributes.title }
        var text = [WCHAR](repeating: 0, count: Int(GetWindowTextLengthW(hwnd)) + 1)
        let length = GetWindowTextW(hwnd, &text, Int32(clamping: text.count))
        return String(decoding: text.prefix(Int(length)), as: UTF16.self)
    }

    var outerSize: PhysicalSize {
        var bounds = RECT()
        if let hwnd { GetWindowRect(hwnd, &bounds) }
        return PhysicalSize(width: UInt32(clamping: Int64(bounds.right) - Int64(bounds.left)),
                            height: UInt32(clamping: Int64(bounds.bottom) - Int64(bounds.top)))
    }

    var surfacePosition: PhysicalPosition {
        guard let hwnd else { return PhysicalPosition(x: 0, y: 0) }
        var point = POINT()
        guard ClientToScreen(hwnd, &point) else { return PhysicalPosition(x: 0, y: 0) }
        let origin = outerPosition
        return PhysicalPosition(x: Int32(clamping: Int64(point.x) - Int64(origin.x)),
                                y: Int32(clamping: Int64(point.y) - Int64(origin.y)))
    }

    var isResizable: Bool { attributes.isResizable }
    var isDecorated: Bool { attributes.hasDecorations }
    var hasFocus: Bool { hwnd.map { GetFocus() == $0 } ?? false }
    var enabledButtons: WindowButtons { attributes.windows.buttons }
    var theme: WindowTheme { attributes.windows.theme ?? win32SystemTheme() }
    var kind: WindowsWindowKind { attributes.windows.kind }
    var positioner: WindowsWindowPositioner? { attributes.windows.positioner }
    var isIMEEnabled: Bool { ime.isEnabled }

    private var extendedStyle: DWORD {
        var style: DWORD = 0
        if !attributes.windows.skipTaskbar && !attributes.windows.isChild && attributes.windows.owner == nil && kind == .window {
            style |= DWORD(WS_EX_APPWINDOW)
        }
        if attributes.windows.skipTaskbar { style |= DWORD(WS_EX_TOOLWINDOW) }
        if !attributes.windows.activate && !attributes.windows.isChild { style |= DWORD(WS_EX_NOACTIVATE) }
        if attributes.windows.acceptFileDrops && dropTarget == nil { style |= DWORD(WS_EX_ACCEPTFILES) }
        if attributes.windows.noRedirectionBitmap { style |= DWORD(WS_EX_NOREDIRECTIONBITMAP) }
        if !cursorHitTest { style |= DWORD(WS_EX_TRANSPARENT | WS_EX_LAYERED) }
        return style
    }

    func setMinSurfaceSize(_ size: SurfaceSize?) { attributes.minSurfaceSize = size; enforceSizeLimits() }
    func setMaxSurfaceSize(_ size: SurfaceSize?) { attributes.maxSurfaceSize = size; enforceSizeLimits() }

    func focus() {
        guard let hwnd, isVisible, !isMinimized else { return }
        if SetForegroundWindow(hwnd) { SetFocus(hwnd) }
    }

    func requestUserAttention(_ attention: UserAttention?) {
        guard let hwnd else { return }
        let flags: DWORD = switch attention {
        case .informational: DWORD(FLASHW_TRAY)
        case .critical: DWORD(FLASHW_ALL | FLASHW_TIMERNOFG)
        case nil: DWORD(FLASHW_STOP)
        }
        var info = FLASHWINFO(cbSize: UINT(MemoryLayout<FLASHWINFO>.size), hwnd: hwnd, dwFlags: flags,
                              uCount: attention == .informational ? 3 : 0, dwTimeout: 0)
        FlashWindowEx(&info)
    }

    func setEnabled(_ enabled: Bool) { if let hwnd { EnableWindow(hwnd, enabled) } }

    private func holdModalOwner() {
        guard attributes.windows.modal, disabledOwner == nil,
              let address = attributes.windows.owner, let owner = HWND(bitPattern: address), IsWindow(owner) else { return }
        var state = context.modalOwners[address] ?? (0, IsWindowEnabled(owner))
        state.count += 1
        context.modalOwners[address] = state
        disabledOwner = owner
        if state.count == 1 { EnableWindow(owner, false) }
    }

    func setPositioner(_ positioner: WindowsWindowPositioner?) throws {
        guard let hwnd else { throw MadoError.operationUnavailable("Positioning a closed window") }
        let address = UInt(bitPattern: hwnd)
        guard let positioner else {
            attributes.windows.positioner = nil
            context.anchoredPopups.removeValue(forKey: address)
            return
        }
        guard kind == .popup, !attributes.windows.isChild, attributes.windows.owner != nil else {
            throw MadoError.operationUnavailable("Anchored placement requires an owned popup window")
        }
        let previous = attributes.windows.positioner
        attributes.windows.positioner = positioner
        do { try repositionPopup() }
        catch { attributes.windows.positioner = previous; throw error }
        context.anchoredPopups[address] = Win32WindowReference(self)
    }

    private func repositionPopup() throws {
        guard let hwnd, let positioner, let owner = attributes.windows.owner.flatMap({ HWND(bitPattern: $0) }) else { return }
        var point = POINT()
        guard ClientToScreen(owner, &point) else { throw win32Error("ClientToScreen for popup anchor") }
        let monitor = MonitorFromPoint(point, DWORD(MONITOR_DEFAULTTONEAREST))
        var info = MONITORINFO()
        info.cbSize = DWORD(MemoryLayout<MONITORINFO>.size)
        guard GetMonitorInfoW(monitor, &info) else { throw win32Error("GetMonitorInfoW") }
        let work = info.rcWork
        let placement = positioner.place(owner: PhysicalPosition(x: point.x, y: point.y), window: outerSize,
                                         clipX: work.left...work.right, clipY: work.top...work.bottom)
        guard SetWindowPos(hwnd, nil, placement.x, placement.y, max(1, placement.width), max(1, placement.height),
                           UINT(SWP_NOACTIVATE | SWP_NOZORDER)) else { throw win32Error("SetWindowPos for popup") }
    }

    private func releaseModalOwner() {
        guard let owner = disabledOwner else { return }
        disabledOwner = nil
        let address = UInt(bitPattern: owner)
        guard var state = context.modalOwners[address] else { return }
        state.count -= 1
        if state.count == 0 {
            context.modalOwners.removeValue(forKey: address)
            if state.restoreEnabled && IsWindow(owner) { EnableWindow(owner, true) }
        } else { context.modalOwners[address] = state }
    }

    func setEnabledButtons(_ buttons: WindowButtons) {
        attributes.windows.buttons = buttons
        if !isFullscreen { refreshStyle() }
        updateSystemMenu()
    }

    private func updateSystemMenu() {
        guard let hwnd, let menu = GetSystemMenu(hwnd, false) else { return }
        EnableMenuItem(menu, UINT(SC_CLOSE), UINT(MF_BYCOMMAND | (enabledButtons.contains(.close) ? MF_ENABLED : MF_GRAYED)))
        DrawMenuBar(hwnd)
    }

    func setWindowLevel(_ level: WindowLevel) {
        attributes.windows.level = level
        guard let hwnd, !attributes.windows.isChild else { return }
        // These are pointer-valued Win32 constants.
        let insertion = switch level {
        case .normal: HWND(bitPattern: UInt(bitPattern: -2))
        case .alwaysOnTop: HWND(bitPattern: UInt(bitPattern: -1))
        case .alwaysOnBottom: HWND(bitPattern: 1)
        }
        if level == .alwaysOnBottom {
            SetWindowPos(hwnd, HWND(bitPattern: UInt(bitPattern: -2)), 0, 0, 0, 0,
                         UINT(SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOOWNERZORDER))
        }
        SetWindowPos(hwnd, insertion, 0, 0, 0, 0, UINT(SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOOWNERZORDER))
    }

    func setSkipTaskbar(_ skip: Bool) {
        guard skip != attributes.windows.skipTaskbar else { return }
        attributes.windows.skipTaskbar = skip
        guard let hwnd else { return }
        let wasVisible = isVisible
        if wasVisible { ShowWindow(hwnd, SW_HIDE) }
        refreshExtendedStyle()
        if wasVisible { ShowWindow(hwnd, SW_SHOWNOACTIVATE) }
    }

    private func refreshExtendedStyle() {
        guard let hwnd else { return }
        let managed = DWORD(WS_EX_APPWINDOW | WS_EX_ACCEPTFILES | WS_EX_TOOLWINDOW
            | WS_EX_NOREDIRECTIONBITMAP | WS_EX_TRANSPARENT | WS_EX_LAYERED)
        let previous = DWORD(truncatingIfNeeded: GetWindowLongPtrW(hwnd, GWL_EXSTYLE))
        SetWindowLongPtrW(hwnd, GWL_EXSTYLE, LONG_PTR((previous & ~managed) | extendedStyle))
        if !cursorHitTest { SetLayeredWindowAttributes(hwnd, 0, 255, DWORD(LWA_ALPHA)) }
        SetWindowPos(hwnd, nil, 0, 0, 0, 0,
                     UINT(SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED))
    }

    func setTransparent(_ transparent: Bool) {
        attributes.windows.transparent = transparent
        try? updateFrame()
        requestRedraw()
    }

    func setUndecoratedShadow(_ enabled: Bool) throws {
        undecoratedShadow = enabled
        try updateFrame()
    }

    private func updateFrame() throws {
        guard let hwnd else { throw MadoError.operationUnavailable("DWM frame on a closed window") }
        let margin: Int32 = attributes.windows.transparent ? -1 : (undecoratedShadow && !isDecorated ? 1 : 0)
        var margins = MARGINS(cxLeftWidth: margin, cxRightWidth: margin, cyTopHeight: margin, cyBottomHeight: margin)
        let status = DwmExtendFrameIntoClientArea(hwnd, &margins)
        if status < 0 { throw MadoError.systemCall("DwmExtendFrameIntoClientArea", code: UInt32(bitPattern: status)) }
    }

    func setContentProtected(_ protected: Bool) throws {
        guard let hwnd else { throw MadoError.operationUnavailable("Content protection on a closed window") }
        // WDA_EXCLUDEFROMCAPTURE is 0x11 on Windows 10 version 2004 and later.
        guard SetWindowDisplayAffinity(hwnd, protected ? 0x11 : 0) else { throw win32Error("SetWindowDisplayAffinity") }
    }

    func setTheme(_ theme: WindowTheme?) {
        attributes.windows.theme = theme
        applyTheme()
    }

    private func applyTheme() {
        guard hwnd != nil else { return }
        let current = theme
        try? setDWMValue(20, current == .dark ? 1 : 0)
        if lastTheme != current { lastTheme = current; events(.themeChanged(current)) }
    }

    func setBackdrop(_ backdrop: WindowBackdrop) throws { try setDWMValue(38, backdrop.rawValue) }
    func setCornerPreference(_ corners: WindowCorners) throws { try setDWMValue(33, corners.rawValue) }
    func setDWMColor(_ attribute: DWORD, _ color: WindowColor?) throws {
        try setDWMValue(attribute, color?.value ?? UInt32.max)
    }

    private func setDWMValue(_ attribute: DWORD, _ value: UInt32) throws {
        guard let hwnd else { throw MadoError.operationUnavailable("DWM attribute on a closed window") }
        var value = value
        let status = DwmSetWindowAttribute(hwnd, attribute, &value, DWORD(MemoryLayout<UInt32>.size))
        if status < 0 { throw MadoError.systemCall("DwmSetWindowAttribute", code: UInt32(bitPattern: status)) }
    }

    private func applyWindowOptions() {
        updateSystemMenu()
        lastTheme = theme
        applyTheme()
        if attributes.windows.level != .normal { setWindowLevel(attributes.windows.level) }
        if attributes.windows.transparent { setTransparent(true) }
        if let icon = attributes.windows.icon { try? setIcon(icon, taskbar: false) }
        if let icon = attributes.windows.taskbarIcon { try? setIcon(icon, taskbar: true) }
        if let backdrop = attributes.windows.backdrop { try? setBackdrop(backdrop) }
        if let corners = attributes.windows.corners { try? setCornerPreference(corners) }
        if let color = attributes.windows.borderColor { try? setDWMColor(34, color) }
        if let color = attributes.windows.titleBackgroundColor { try? setDWMColor(35, color) }
        if let color = attributes.windows.titleTextColor { try? setDWMColor(36, color) }
    }

    func setIcon(_ image: WindowImage?, taskbar: Bool) throws {
        let icon = try image.map { try win32Image($0, hotspot: nil) }
        try applyIcon(icon, taskbar: taskbar)
    }

    func loadIcon(file: String, taskbar: Bool) throws {
        guard !file.utf16.contains(0), let raw = withWideString(file, {
            LoadImageW(nil, $0, UINT(IMAGE_ICON), 0, 0, UINT(LR_LOADFROMFILE | LR_DEFAULTSIZE))
        }) else { throw win32Error("LoadImageW file") }
        try applyIcon(HICON(bitPattern: UInt(bitPattern: raw)), taskbar: taskbar)
    }

    func loadIcon(resource: WindowsIconResource, module: UInt?, taskbar: Bool) throws {
        let instance = module.flatMap { HINSTANCE(bitPattern: $0) } ?? GetModuleHandleW(nil)
        func load(_ name: UnsafePointer<WCHAR>?) -> HANDLE? {
            LoadImageW(instance, name, UINT(IMAGE_ICON), 0, 0, UINT(LR_DEFAULTSIZE))
        }
        let raw: HANDLE?
        switch resource {
        case .id(let id): raw = load(win32Resource(id))
        case .name(let name):
            guard !name.utf16.contains(0) else { throw MadoError.operationUnavailable("Invalid Windows icon resource name") }
            raw = withWideString(name) { load($0) }
        }
        guard let raw else { throw win32Error("LoadImageW resource") }
        try applyIcon(HICON(bitPattern: UInt(bitPattern: raw)), taskbar: taskbar)
    }

    private func applyIcon(_ icon: HICON?, taskbar: Bool) throws {
        guard let hwnd else {
            if let icon { DestroyIcon(icon) }
            throw MadoError.operationUnavailable("Icon on a closed window")
        }
        let previous = taskbar ? taskbarIcon : windowIcon
        if taskbar { taskbarIcon = icon } else { windowIcon = icon }
        SendMessageW(hwnd, UINT(WM_SETICON), WPARAM(taskbar ? ICON_BIG : ICON_SMALL), icon.map { LPARAM(Int(bitPattern: $0)) } ?? 0)
        if let previous { DestroyIcon(previous) }
    }

    func setCustomCursor(_ image: WindowImage, hotspot: PhysicalPosition) throws {
        guard hwnd != nil else { throw MadoError.operationUnavailable("Cursor on a closed window") }
        let cursor = try win32Image(image, hotspot: hotspot)
        let previous = customCursor
        customCursor = cursor
        if pointerInside || previous.map({ GetCursor() == $0 }) == true { applyCursor() }
        if let previous { DestroyCursor(previous) }
    }

    private func releaseImages() {
        if let customCursor {
            if GetCursor() == customCursor { SetCursor(LoadCursorW(nil, win32Resource(32512))) }
            DestroyCursor(customCursor)
            self.customCursor = nil
        }
        if let windowIcon { DestroyIcon(windowIcon); self.windowIcon = nil }
        if let taskbarIcon { DestroyIcon(taskbarIcon); self.taskbarIcon = nil }
    }

    func setCursorVisible(_ visible: Bool) {
        cursorVisible = visible
        if pointerInside { applyCursor() }
    }

    func setCursorPosition(_ position: PhysicalPosition) throws {
        guard let hwnd else { throw MadoError.operationUnavailable("Cursor position on a closed window") }
        var point = POINT(x: position.x, y: position.y)
        guard ClientToScreen(hwnd, &point) else { throw win32Error("ClientToScreen") }
        if cursorGrab == .locked, hasFocus {
            lockedCursorPosition = point
            try updateCursorClip()
        }
        guard SetCursorPos(point.x, point.y) else { throw win32Error("SetCursorPos") }
    }

    func setCursorGrab(_ mode: CursorGrabMode) throws {
        guard hwnd != nil else { throw MadoError.operationUnavailable("Cursor grab on a closed window") }
        let previous = cursorGrab
        let previousPoint = lockedCursorPosition
        if mode != cursorGrab { lockedCursorPosition = nil }
        cursorGrab = mode
        do { try updateCursorClip() }
        catch {
            cursorGrab = previous
            lockedCursorPosition = previousPoint
            try? updateCursorClip()
            throw error
        }
    }

    private func updateCursorClip() throws {
        guard let hwnd, cursorGrab != .none, hasFocus, !isMinimized else { releaseCursorClip(); return }
        var bounds = RECT()
        guard GetClientRect(hwnd, &bounds) else { throw win32Error("GetClientRect") }
        var first = POINT(x: bounds.left, y: bounds.top)
        var last = POINT(x: bounds.right, y: bounds.bottom)
        guard ClientToScreen(hwnd, &first), ClientToScreen(hwnd, &last) else { throw win32Error("ClientToScreen") }
        guard first.x < last.x && first.y < last.y else { releaseCursorClip(); return }
        if cursorGrab == .locked {
            var point = POINT()
            if let lockedCursorPosition { point = lockedCursorPosition }
            else if !GetCursorPos(&point) { throw win32Error("GetCursorPos") }
            point.x = min(max(point.x, first.x), last.x - 1)
            point.y = min(max(point.y, first.y), last.y - 1)
            lockedCursorPosition = point
            first = point
            last = POINT(x: point.x + 1, y: point.y + 1)
        }
        bounds = RECT(left: first.x, top: first.y, right: last.x, bottom: last.y)
        guard ClipCursor(&bounds) else { throw win32Error("ClipCursor") }
        context.clipOwner = self
    }

    private func releaseCursorClip() {
        if context.clipOwner === self {
            ClipCursor(nil)
            context.clipOwner = nil
        }
        lockedCursorPosition = nil
    }

    func startSystemDrag(_ direction: ResizeDirection?) throws {
        guard let hwnd, !isFullscreen, !attributes.windows.isChild else {
            throw MadoError.operationUnavailable("System drag for this window")
        }
        let hit = switch direction {
        case nil: HTCAPTION
        case .north: HTTOP
        case .northEast: HTTOPRIGHT
        case .east: HTRIGHT
        case .southEast: HTBOTTOMRIGHT
        case .south: HTBOTTOM
        case .southWest: HTBOTTOMLEFT
        case .west: HTLEFT
        case .northWest: HTTOPLEFT
        }
        var point = POINT()
        guard GetCursorPos(&point) else { throw win32Error("GetCursorPos") }
        ReleaseCapture()
        let packed = UInt32(UInt16(truncatingIfNeeded: point.x)) | UInt32(UInt16(truncatingIfNeeded: point.y)) << 16
        guard PostMessageW(hwnd, UINT(WM_NCLBUTTONDOWN), WPARAM(hit), LPARAM(packed)) else {
            throw win32Error("PostMessageW")
        }
    }

    func showWindowMenu(at position: PhysicalPosition) {
        guard let hwnd, let menu = GetSystemMenu(hwnd, false) else { return }
        var point = POINT(x: position.x, y: position.y)
        guard ClientToScreen(hwnd, &point) else { return }
        let command = mado_win32_track_system_menu(menu, hwnd, point.x, point.y)
        if command != 0 { PostMessageW(hwnd, UINT(WM_SYSCOMMAND), WPARAM(command), 0) }
    }

    func resetDeadKeys() {
        let code = UINT(VK_SPACE)
        let scan = MapVirtualKeyW(code, UINT(MAPVK_VK_TO_VSC))
        var keyboard = [BYTE](repeating: 0, count: 256)
        var text = [WCHAR](repeating: 0, count: 8)
        _ = ToUnicode(code, scan, &keyboard, &text, Int32(text.count), 0)
        context.keyboard.resetDeadKey()
    }

    func setExclusiveFullscreen(_ mode: WindowsVideoMode) throws {
        guard let hwnd, !attributes.windows.isChild,
              let monitor = win32MonitorHandle(named: mode.monitor.name) else {
            throw MadoError.operationUnavailable("Exclusive fullscreen on this display")
        }
        if exclusiveVideoMode == mode { return }
        if exclusiveVideoMode?.monitor.name != mode.monitor.name,
           context.exclusiveDisplays.contains(mode.monitor.name) {
            throw MadoError.operationUnavailable("Display already in exclusive fullscreen")
        }
        var next = mode.settings()
        let tested = withWideString(mode.monitor.name) { ChangeDisplaySettingsExW($0, &next, nil, DWORD(CDS_TEST), nil) }
        guard tested == DISP_CHANGE_SUCCESSFUL else { throw MadoError.systemCall("ChangeDisplaySettingsExW", code: UInt32(bitPattern: tested)) }
        let placement = fullscreenPlacement == nil ? try currentPlacement(hwnd) : nil
        if exclusiveVideoMode != nil { try restoreDisplayMode() }
        guard let original = win32DisplaySettings(mode.monitor.name, DWORD.max) else {
            throw win32Error("EnumDisplaySettingsW")
        }
        let applied = withWideString(mode.monitor.name) { ChangeDisplaySettingsExW($0, &next, nil, DWORD(CDS_FULLSCREEN), nil) }
        guard applied == DISP_CHANGE_SUCCESSFUL else { throw MadoError.systemCall("ChangeDisplaySettingsExW", code: UInt32(bitPattern: applied)) }
        restoredDisplayMode = original
        exclusiveVideoMode = mode
        context.exclusiveDisplays.insert(mode.monitor.name)
        do { try enterFullscreen(hwnd, monitor: win32MonitorHandle(named: mode.monitor.name) ?? monitor, placement: placement) }
        catch { try? restoreDisplayMode(); throw error }
    }

    func setBorderlessFullscreen(on display: Monitor?) throws {
        guard let hwnd, !attributes.windows.isChild else { throw MadoError.operationUnavailable("Borderless fullscreen") }
        let monitor: HMONITOR?
        if let display { monitor = win32MonitorHandle(named: display.name) }
        else { monitor = MonitorFromWindow(hwnd, DWORD(MONITOR_DEFAULTTONEAREST)) }
        guard let monitor else { throw MadoError.displayUnavailable }
        try restoreDisplayMode()
        try enterFullscreen(hwnd, monitor: monitor)
    }

    private func currentPlacement(_ hwnd: HWND) throws -> WINDOWPLACEMENT {
        var result = WINDOWPLACEMENT()
        result.length = UINT(MemoryLayout<WINDOWPLACEMENT>.size)
        guard GetWindowPlacement(hwnd, &result) else { throw win32Error("GetWindowPlacement") }
        return result
    }

    private func enterFullscreen(_ hwnd: HWND, monitor: HMONITOR, placement: WINDOWPLACEMENT? = nil) throws {
        var info = MONITORINFO()
        info.cbSize = DWORD(MemoryLayout<MONITORINFO>.size)
        guard GetMonitorInfoW(monitor, &info) else { throw win32Error("GetMonitorInfoW") }
        let previous = fullscreenPlacement
        if previous == nil {
            let placement = try placement ?? currentPlacement(hwnd)
            if isVisible && (isMaximized || isMinimized) { ShowWindow(hwnd, SW_RESTORE) }
            fullscreenPlacement = placement
            setWindowStyle(hwnd)
        }
        let bounds = info.rcMonitor
        if !SetWindowPos(hwnd, nil, bounds.left, bounds.top, bounds.right - bounds.left, bounds.bottom - bounds.top,
                         UINT(SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED)) {
            let error = win32Error("SetWindowPos")
            if previous == nil, var placement = fullscreenPlacement {
                fullscreenPlacement = nil
                setWindowStyle(hwnd)
                SetWindowPlacement(hwnd, &placement)
            }
            throw error
        }
    }

    private func restoreDisplayMode() throws {
        guard let mode = exclusiveVideoMode, var original = restoredDisplayMode else { return }
        let status = withWideString(mode.monitor.name) { ChangeDisplaySettingsExW($0, &original, nil, 0, nil) }
        guard status == DISP_CHANGE_SUCCESSFUL else {
            throw MadoError.systemCall("ChangeDisplaySettingsExW restore", code: UInt32(bitPattern: status))
        }
        context.exclusiveDisplays.remove(mode.monitor.name)
        exclusiveVideoMode = nil
        restoredDisplayMode = nil
    }
}

extension Win32Window: NativeWindow {}

private func win32SystemTheme() -> WindowTheme {
    var light: DWORD = 1
    var count = DWORD(MemoryLayout<DWORD>.size)
    withWideString("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize") { path in
        withWideString("AppsUseLightTheme") { value in
            _ = RegGetValueW(HKEY_CURRENT_USER, path, value, DWORD(RRF_RT_REG_DWORD), nil, &light, &count)
        }
    }
    return light == 0 ? .dark : .light
}
#endif
