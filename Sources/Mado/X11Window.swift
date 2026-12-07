#if os(Linux)
import CX11
import Foundation

final class X11Window: LinuxWindowControls {
    var linuxDropHandler: LinuxDropHandler?
    let id: UInt
    private unowned let owner: X11EventLoop
    private let display: OpaquePointer
    let root: UInt
    private let screen: Int32
    private let colormap: Colormap
    private let dpiScale: Double
    private var attributes: WindowAttributes
    private let events: (WindowEvent) -> Void
    private var inputContext: XIC?
    private let ime: X11IME
    private var imeEnabled = false
    private var focused = false
    private static let eventMask = StructureNotifyMask | ExposureMask | FocusChangeMask | KeyPressMask | KeyReleaseMask
        | PointerMotionMask | EnterWindowMask | LeaveWindowMask | ButtonPressMask | ButtonReleaseMask | PropertyChangeMask
    private var isAlive = true
    private var wantsVisible = false
    private var requestedSize: PhysicalSize
    private var lastSize: PhysicalSize?
    private var lastPosition: PhysicalPosition?
    private var cursor: Cursor = 0
    private var pressedKeys: Set<UInt32> = []
    private var modifiers: Modifiers = []
    private var modifierKeys: ModifierKeys = []
    private var cursorGrab: CursorGrabMode = .none
    private var level: WindowLevel = .normal
    private var attention = false
    private var lastButton: UInt32 = 1
    private var lastInputTime: Time = 0
    private var previousMode: X11CrtcConfiguration?
    private(set) var dragPress: XButtonEvent?
    private(set) var dragPressDevice: Int32?

    init(owner: X11EventLoop, display: OpaquePointer, attributes: WindowAttributes,
         events: @escaping (WindowEvent) -> Void) throws {
        self.owner = owner
        self.display = display
        self.attributes = attributes
        self.events = events
        ime = X11IME(events: events)
        let screen = attributes.linux.x11Screen ?? XDefaultScreen(display)
        guard screen >= 0, screen < XScreenCount(display) else { throw MadoError.operationUnavailable("X11 screen") }
        self.screen = screen
        root = XRootWindow(display, screen)
        dpiScale = x11Scale(display)
        requestedSize = Self.x11Size(attributes.surfaceSize.physical(at: dpiScale))
        var color: Colormap = 0
        id = mado_x11_create_window(
            display, screen, attributes.linux.x11ParentWindow ?? root, attributes.linux.x11Visual ?? 0,
            attributes.position?.x ?? 0, attributes.position?.y ?? 0, requestedSize.width, requestedSize.height,
            attributes.linux.x11OverrideRedirect ? 1 : 0, &color
        )
        colormap = color
        guard id != 0 else {
            if color != 0 { XFreeColormap(display, color) }
            throw MadoError.operationUnavailable("X11 window creation with the requested screen, parent and visual")
        }
        XSelectInput(display, id, Self.eventMask)
        if owner.supportsTouch || owner.supportsSmoothScroll {
            mado_x11_select_window_input(display, id, owner.supportsTouch ? 1 : 0, owner.supportsSmoothScroll ? 1 : 0)
        }
        var delete = atom("WM_DELETE_WINDOW")
        XSetWMProtocols(display, id, &delete, 1)
        if let inputMethod = owner.inputMethod {
            inputContext = mado_create_input_context(inputMethod, id)
            if let inputContext { mado_x11_select_ime_events(display, id, inputContext, Self.eventMask) }
        }
        setTitle(attributes.title)
        setLongProperty(atom("_NET_WM_PID"), type: atom("CARDINAL"), values: [UInt(ProcessInfo.processInfo.processIdentifier)])
        let app = attributes.linux.applicationID ?? "org.mado.window"
        mado_x11_class(display, id, attributes.linux.instanceName ?? app, app)
        if let parent = attributes.linux.x11TransientFor { XSetTransientForHint(display, id, parent) }
        let windowTypes = attributes.linux.x11WindowTypes.isEmpty && attributes.linux.x11TransientFor != nil
            ? [.dialog] : attributes.linux.x11WindowTypes
        if !windowTypes.isEmpty {
            setLongProperty(atom("_NET_WM_WINDOW_TYPE"), type: atom("ATOM"),
                            values: windowTypes.map { atom("_NET_WM_WINDOW_TYPE_" + $0.rawValue) })
        }
        if let token = attributes.linux.activationToken { setStringProperty("_NET_STARTUP_ID", token) }
        setTheme(attributes.linux.theme)
        if let icon = attributes.linux.x11WindowIcon { try? setIcon(icon) }
        applySizeHints()
        setDecorations(attributes.hasDecorations)
        applyInitialState()
        setVisible(attributes.isVisible)
        if let token = attributes.linux.activationToken { completeStartup(token) }
        publishGeometry()
        XFlush(display)
    }

    var nativeHandle: NativeWindowHandle? { isAlive ? .x11(display: display, window: id) : nil }

    func setIMEEnabled(_ enabled: Bool) throws {
        guard isAlive, let method = owner.inputMethod else { throw MadoError.operationUnavailable("X11 input method") }
        guard imeEnabled != enabled else { return }
        let next = enabled ? ime.makeContext(method, window: id) ?? mado_create_input_context(method, id)
            : mado_create_input_context(method, id)
        guard let next else { throw MadoError.operationUnavailable("X11 input context") }
        if let inputContext {
            if focused { XUnsetICFocus(inputContext) }
            XDestroyIC(inputContext)
        }
        ime.clear()
        inputContext = next
        imeEnabled = enabled
        mado_x11_select_ime_events(display, id, next, Self.eventMask)
        if enabled { ime.applyArea(to: next) }
        if focused { XSetICFocus(next) }
        events(.ime(enabled ? .enabled : .disabled))
    }

    func setIMECursorArea(position: PhysicalPosition, size: PhysicalSize) throws {
        guard isAlive, owner.inputMethod != nil else { throw MadoError.operationUnavailable("X11 input method") }
        ime.area = (position, size)
        if imeEnabled, let inputContext { ime.applyArea(to: inputContext) }
    }

    func setIMESurroundingText(_ context: IMESurroundingText) throws {
        throw MadoError.operationUnavailable("X11 IME surrounding text")
    }
    var scaleFactor: Double { dpiScale }
    var title: String { attributes.title }
    var hasFocus: Bool { isAlive && focused }
    var isResizable: Bool { isAlive && attributes.isResizable }
    var isDecorated: Bool { isAlive && attributes.hasDecorations }
    var dropFormats: [String] { attributes.linux.dropFormats.filter { (try? validateLinuxTransferFormat($0)) != nil } }
    var dropAction: LinuxDragAction { attributes.linux.dropAction }
    var isVisible: Bool { isAlive && wantsVisible }

    var surfaceSize: PhysicalSize {
        var info = XWindowAttributes()
        guard isAlive, XGetWindowAttributes(display, id, &info) != 0 else {
            return PhysicalSize(width: 0, height: 0)
        }
        return PhysicalSize(width: UInt32(clamping: info.width), height: UInt32(clamping: info.height))
    }

    var outerPosition: PhysicalPosition {
        guard isAlive else { return PhysicalPosition(x: 0, y: 0) }
        var x: Int32 = 0
        var y: Int32 = 0
        var child: UInt = 0
        XTranslateCoordinates(display, id, root, 0, 0, &x, &y, &child)
        let extents = property("_NET_FRAME_EXTENTS", type: atom("CARDINAL"))
        if extents.count >= 4 {
            x = Int32(clamping: Int64(x) - Int64(UInt32(truncatingIfNeeded: extents[0])))
            y = Int32(clamping: Int64(y) - Int64(UInt32(truncatingIfNeeded: extents[2])))
        }
        return PhysicalPosition(x: x, y: y)
    }

    var isMaximized: Bool {
        guard isAlive else { return false }
        let state = windowState
        return state.contains(atom("_NET_WM_STATE_MAXIMIZED_VERT"))
            && state.contains(atom("_NET_WM_STATE_MAXIMIZED_HORZ"))
    }

    var isMinimized: Bool { isAlive && windowState.contains(atom("_NET_WM_STATE_HIDDEN")) }
    var isFullscreen: Bool { isAlive && windowState.contains(atom("_NET_WM_STATE_FULLSCREEN")) }
    var currentMonitor: Monitor? {
        guard isAlive else { return nil }
        return x11Monitor(containing: outerPosition, size: surfaceSize, monitors: x11Monitors(display, screen: screen))
    }

    func setTitle(_ title: String) {
        guard isAlive else { return }
        attributes.title = title
        let bytes = Array(title.utf8)
        XStoreName(display, id, title)
        XChangeProperty(display, id, atom("_NET_WM_NAME"), atom("UTF8_STRING"), 8, PropModeReplace,
                        bytes, Int32(clamping: bytes.count))
        XFlush(display)
    }

    func setVisible(_ visible: Bool) {
        guard isAlive, wantsVisible != visible else { return }
        wantsVisible = visible
        if visible {
            XMapRaised(display, id)
        } else {
            if attributes.linux.x11ParentWindow != nil || attributes.linux.x11OverrideRedirect { XUnmapWindow(display, id) }
            else { XWithdrawWindow(display, id, screen) }
        }
        XFlush(display)
    }

    func setResizable(_ resizable: Bool) {
        guard isAlive, attributes.isResizable != resizable else { return }
        if !resizable { requestedSize = Self.x11Size(surfaceSize) }
        attributes.isResizable = resizable
        applySizeHints()
        XFlush(display)
    }

    func setDecorations(_ decorated: Bool) {
        guard isAlive else { return }
        attributes.hasDecorations = decorated
        let hint = atom("_MOTIF_WM_HINTS")
        // The decorations flag is bit 1. Xlib expects each 32-bit item in a native long.
        let values: [UInt] = [2, 0, decorated ? 1 : 0, 0, 0]
        setLongProperty(hint, type: hint, values: values)
        XFlush(display)
    }

    func setMaximized(_ maximized: Bool) {
        guard isAlive else { return }
        attributes.isMaximized = maximized
        changeState(maximized, atom("_NET_WM_STATE_MAXIMIZED_VERT"), atom("_NET_WM_STATE_MAXIMIZED_HORZ"))
    }

    func setMinimized(_ minimized: Bool) {
        guard isVisible else { return }
        if minimized {
            XIconifyWindow(display, id, screen)
        } else {
            XMapRaised(display, id)
        }
        XFlush(display)
    }

    func setFullscreen(_ fullscreen: Bool) {
        guard isAlive else { return }
        if !fullscreen {
            do { try restoreVideoMode() } catch { return }
        }
        attributes.isFullscreen = fullscreen
        changeState(fullscreen, atom("_NET_WM_STATE_FULLSCREEN"))
    }

    func setCursor(_ icon: CursorIcon?) {
        guard isAlive else { return }
        let previous = cursor
        if let icon {
            let shape = switch icon {
            case .arrow: XC_left_ptr
            case .text: XC_xterm
            case .crosshair: XC_crosshair
            case .pointingHand: XC_hand2
            case .wait: XC_watch
            case .move: XC_fleur
            case .notAllowed: XC_X_cursor
            case .resizeHorizontal: XC_sb_h_double_arrow
            case .resizeVertical: XC_sb_v_double_arrow
            }
            cursor = XCreateFontCursor(display, UInt32(shape))
        } else {
            var foreground = XColor()
            var background = XColor()
            let bitmap = XCreateBitmapFromData(display, id, "\0", 1, 1)
            guard bitmap != 0 else { return }
            cursor = XCreatePixmapCursor(display, bitmap, bitmap, &foreground, &background, 0, 0)
            XFreePixmap(display, bitmap)
        }
        XDefineCursor(display, id, cursor)
        if previous != 0 { XFreeCursor(display, previous) }
        XFlush(display)
    }

    func setOuterPosition(_ position: PhysicalPosition) {
        guard isAlive else { return }
        attributes.position = position
        XMoveWindow(display, id, position.x, position.y)
        XFlush(display)
    }

    func requestSurfaceSize(_ size: SurfaceSize) {
        guard isAlive else { return }
        requestedSize = Self.x11Size(size.physical(at: scaleFactor))
        applySizeHints()
        XResizeWindow(display, id, requestedSize.width, requestedSize.height)
        XFlush(display)
    }

    func requestRedraw() {
        if isAlive { events(.redrawRequested) }
    }

    func requestClose() {
        if isAlive { events(.closeRequested) }
    }

    func destroy() {
        guard isAlive else { return }
        didDestroy()
        XDestroyWindow(display, id)
        XFlush(display)
    }

    func handleEvent(_ event: inout XEvent) {
        switch event.type {
        case ConfigureNotify: publishGeometry()
        case MapNotify: events(.occluded(false))
        case UnmapNotify: events(.occluded(true))
        case Expose where event.xexpose.count == 0: requestRedraw()
        case ClientMessage where event.xclient.message_type == atom("WM_PROTOCOLS"):
            if mado_first_client_data(event.xclient) == Int(atom("WM_DELETE_WINDOW")) { requestClose() }
        case DestroyNotify: didDestroy()
        case FocusIn where event.xfocus.detail != NotifyInferior:
            focused = true
            if let inputContext { XSetICFocus(inputContext) }
            events(.focused(true))
        case FocusOut where event.xfocus.detail != NotifyInferior:
            focused = false
            if cursorGrab != .none { try? setCursorGrab(.none) }
            if let inputContext {
                if imeEnabled, let cancelled = Xutf8ResetIC(inputContext) { XFree(cancelled) }
                XUnsetICFocus(inputContext)
            }
            ime.clear()
            pressedKeys.removeAll()
            updateModifiers([])
            if !modifierKeys.isEmpty {
                modifierKeys = []
                events(.modifierKeysChanged([]))
            }
            dragPress = nil
            dragPressDevice = nil
            events(.focused(false))
        case KeyPress, KeyRelease: handleKey(&event.xkey)
        case EnterNotify where event.xcrossing.mode == NotifyNormal && !owner.supportsSmoothScroll:
            events(.pointerEntered(PhysicalPosition(x: event.xcrossing.x, y: event.xcrossing.y)))
        case LeaveNotify where event.xcrossing.mode == NotifyNormal && !owner.supportsSmoothScroll: events(.pointerLeft)
        case MotionNotify where !owner.supportsSmoothScroll || cursorGrab != .none:
            events(.pointerMoved(PhysicalPosition(x: event.xmotion.x, y: event.xmotion.y)))
        case ButtonPress where !owner.supportsSmoothScroll, ButtonRelease where !owner.supportsSmoothScroll:
            handleButton(event.xbutton)
        default: break
        }
    }

    func emitTouch(_ touch: XIDeviceEvent, phase: TouchPhase) {
        let id = (UInt64(UInt32(bitPattern: touch.sourceid)) << 32) | UInt64(UInt32(bitPattern: touch.detail))
        let point = PhysicalPosition(x: Int32(clamping: Int64(touch.event_x.rounded())),
                                     y: Int32(clamping: Int64(touch.event_y.rounded())))
        events(.touch(TouchEvent(id: id, phase: phase, position: point, pressure: nil)))
    }

    func emit(_ event: WindowEvent) { if isAlive { events(event) } }

    func emitScroll(_ delta: MouseScrollDelta, x: Double, y: Double) {
        emit(.mouseWheel(delta, position: PhysicalPosition(x: Int32(clamping: Int64(x.rounded())),
                                                          y: Int32(clamping: Int64(y.rounded())))))
    }

    func clearDragPress(_ button: UInt32) {
        if dragPress?.button == button {
            dragPress = nil
            dragPressDevice = nil
        }
    }

    func handleDeviceButton(_ input: XIDeviceEvent, pressed: Bool) {
        var button = XButtonEvent()
        button.type = pressed ? ButtonPress : ButtonRelease
        button.window = input.event
        button.root = input.root
        button.time = input.time
        button.x = Int32(clamping: Int64(input.event_x.rounded()))
        button.y = Int32(clamping: Int64(input.event_y.rounded()))
        button.x_root = Int32(clamping: Int64(input.root_x.rounded()))
        button.y_root = Int32(clamping: Int64(input.root_y.rounded()))
        button.button = UInt32(clamping: input.detail)
        handleButton(button, device: input.deviceid)
    }

    private func didDestroy() {
        try? restoreVideoMode()
        if let previousMode { owner.releaseMode(crtc: previousMode.crtc, for: id) }
        isAlive = false
        if let inputContext { XDestroyIC(inputContext) }
        inputContext = nil
        if cursor != 0 { XFreeCursor(display, cursor) }
        if colormap != 0 { XFreeColormap(display, colormap) }
        owner.removeWindow(id)
        events(.destroyed)
    }

    private func publishGeometry() {
        let size = surfaceSize
        if size != lastSize {
            lastSize = size
            events(.surfaceResized(size))
        }
        let position = outerPosition
        if position != lastPosition {
            lastPosition = position
            events(.moved(position))
        }
    }

    private static func x11Size(_ size: PhysicalSize) -> PhysicalSize {
        PhysicalSize(width: min(max(size.width, 1), UInt32(UInt16.max)),
                     height: min(max(size.height, 1), UInt32(UInt16.max)))
    }

    private func applySizeHints() {
        var hints = XSizeHints()
        if let position = attributes.position {
            hints.flags |= Int(USPosition)
            hints.x = position.x
            hints.y = position.y
        }
        if let base = attributes.linux.x11BaseSize {
            let size = Self.x11Size(base.physical(at: scaleFactor))
            hints.flags |= Int(PBaseSize)
            hints.base_width = Int32(size.width)
            hints.base_height = Int32(size.height)
        }
        let minimum = attributes.minSurfaceSize.map { Self.x11Size($0.physical(at: scaleFactor)) }
        let maximum = attributes.maxSurfaceSize.map { Self.x11Size($0.physical(at: scaleFactor)) }
        if let minimum = attributes.isResizable ? minimum : requestedSize {
            hints.flags |= Int(PMinSize)
            hints.min_width = Int32(minimum.width)
            hints.min_height = Int32(minimum.height)
        }
        if let maximum = attributes.isResizable ? maximum : requestedSize {
            hints.flags |= Int(PMaxSize)
            hints.max_width = max(Int32(maximum.width), hints.min_width)
            hints.max_height = max(Int32(maximum.height), hints.min_height)
        }
        if attributes.isResizable, let increments = attributes.linux.x11ResizeIncrements {
            let size = Self.x11Size(increments.physical(at: scaleFactor))
            hints.flags |= Int(PResizeInc)
            hints.width_inc = Int32(size.width)
            hints.height_inc = Int32(size.height)
        }
        XSetWMNormalHints(display, id, &hints)
    }

    private func atom(_ name: String) -> Atom { owner.atom(name, on: display) }

    private var windowState: [Atom] {
        guard isAlive else { return [] }
        return property("_NET_WM_STATE", type: atom("ATOM"))
    }

    private func property(_ name: String, type: Atom) -> [UInt] {
        var actualType: Atom = 0
        var format: Int32 = 0
        var count: UInt = 0
        var remaining: UInt = 0
        var data: UnsafeMutablePointer<UInt8>?
        let status = XGetWindowProperty(display, id, atom(name), 0, 64, 0, type,
                                        &actualType, &format, &count, &remaining, &data)
        guard let data else { return [] }
        defer { XFree(data) }
        guard status == Success, actualType == type, format == 32 else { return [] }
        let values = UnsafeRawPointer(data).assumingMemoryBound(to: UInt.self)
        return Array(UnsafeBufferPointer(start: values, count: Int(count)))
    }

    private func setLongProperty(_ property: Atom, type: Atom, values: [UInt]) {
        let count = Int32(values.count)
        values.withUnsafeBytes { bytes in
            _ = XChangeProperty(display, id, property, type, 32, PropModeReplace,
                                bytes.bindMemory(to: UInt8.self).baseAddress, count)
        }
    }

    private func applyInitialState() {
        var states: [Atom] = []
        if attributes.isFullscreen { states.append(atom("_NET_WM_STATE_FULLSCREEN")) }
        if attributes.isMaximized {
            states.append(atom("_NET_WM_STATE_MAXIMIZED_VERT"))
            states.append(atom("_NET_WM_STATE_MAXIMIZED_HORZ"))
        }
        if level == .alwaysOnTop { states.append(atom("_NET_WM_STATE_ABOVE")) }
        if level == .alwaysOnBottom { states.append(atom("_NET_WM_STATE_BELOW")) }
        if attributes.linux.x11Modal { states.append(atom("_NET_WM_STATE_MODAL")) }
        if attention { states.append(atom("_NET_WM_STATE_DEMANDS_ATTENTION")) }
        setLongProperty(atom("_NET_WM_STATE"), type: atom("ATOM"), values: states)
    }

    private func changeState(_ enabled: Bool, _ first: Atom, _ second: Atom = 0) {
        guard wantsVisible else {
            applyInitialState()
            XFlush(display)
            return
        }
        var event = XEvent()
        event.xclient.type = ClientMessage
        event.xclient.display = display
        event.xclient.window = id
        event.xclient.message_type = atom("_NET_WM_STATE")
        mado_set_client_data(&event.xclient, enabled ? 1 : 0, Int(first), Int(second), 1)
        XSendEvent(display, root, 0, SubstructureRedirectMask | SubstructureNotifyMask, &event)
        XFlush(display)
    }

    private func updateModifiers(_ next: Modifiers) {
        guard modifiers != next else { return }
        modifiers = next
        events(.modifiersChanged(next))
    }

    private func handleKey(_ key: inout XKeyEvent) {
        let pressed = key.type == KeyPress
        if !pressed && !owner.detectableRepeat && XEventsQueued(display, QueuedAfterReading) > 0 {
            var next = XEvent()
            XPeekEvent(display, &next)
            // Older X servers represent repeats with a synthetic release followed by a press.
            if next.type == KeyPress && next.xkey.time == key.time && next.xkey.keycode == key.keycode
                && next.xkey.window == key.window { return }
        }

        var symbol: KeySym = 0
        var consumed: UInt32 = 0
        if XkbLookupKeySym(display, UInt8(clamping: key.keycode), key.state, &consumed, &symbol) == 0 {
            symbol = XLookupKeysym(&key, 0)
        }
        let group = Int32((key.state >> 13) & 3)
        let base = XkbKeycodeToKeysym(display, UInt8(clamping: key.keycode), group, 0)
        var nextModifiers: Modifiers = []
        if key.state & UInt32(ShiftMask) != 0 { nextModifiers.insert(.shift) }
        if key.state & UInt32(ControlMask) != 0 { nextModifiers.insert(.control) }
        if key.state & UInt32(Mod1Mask) != 0 { nextModifiers.insert(.alt) }
        if key.state & UInt32(Mod4Mask) != 0 { nextModifiers.insert(.system) }
        if key.state & UInt32(LockMask) != 0 { nextModifiers.insert(.capsLock) }
        let modifier: Modifiers? = switch base {
        case UInt(XK_Shift_L), UInt(XK_Shift_R): .shift
        case UInt(XK_Control_L), UInt(XK_Control_R): .control
        case UInt(XK_Alt_L), UInt(XK_Alt_R): .alt
        case UInt(XK_Super_L), UInt(XK_Super_R): .system
        default: nil
        }
        let repeatKey = pressed && !pressedKeys.insert(key.keycode).inserted
        if !pressed { pressedKeys.remove(key.keycode) }
        let evdev = key.keycode >= 8 ? key.keycode - 8 : 0
        if linuxUpdateModifierKeys(&modifierKeys, code: evdev, pressed: pressed) { events(.modifierKeysChanged(modifierKeys)) }
        if let modifier {
            let held: ModifierKeys = switch modifier {
            case .shift: [.leftShift, .rightShift]
            case .control: [.leftControl, .rightControl]
            case .alt: [.leftAlt, .rightAlt]
            default: [.leftSystem, .rightSystem]
            }
            if pressed || !held.intersection(modifierKeys).isEmpty { nextModifiers.insert(modifier) }
            else { nextModifiers.remove(modifier) }
        }
        updateModifiers(nextModifiers)
        let allText = pressed ? text(for: &key) : nil
        let text = linuxKeyText(allText)
        events(.keyboardInput(linuxKeyEvent(symbol: UInt32(truncatingIfNeeded: symbol), base: UInt32(truncatingIfNeeded: base),
                                            scanCode: key.keycode, evdev: evdev, pressed: pressed, repeated: repeatKey,
                                            modifiers: modifiers, modifierKeys: modifierKeys, text: text, allText: allText,
                                            synthetic: key.send_event != 0)))
        if pressed && symbol == UInt(XK_BackSpace) && allText == "\u{8}" {
            events(.textInput("\u{8}"))
        } else if let text {
            events(imeEnabled ? .ime(.commit(text)) : .textInput(text))
        }
    }

    private func text(for key: inout XKeyEvent) -> String? {
        var buffer = [CChar](repeating: 0, count: 64)
        var count: Int32
        var text: String
        if let inputContext {
            var status: Int32 = 0
            count = Xutf8LookupString(inputContext, &key, &buffer, Int32(buffer.count), nil, &status)
            if status == XBufferOverflow {
                buffer = [CChar](repeating: 0, count: Int(count))
                count = Xutf8LookupString(inputContext, &key, &buffer, Int32(buffer.count), nil, &status)
            }
            guard status == XLookupChars || status == XLookupBoth, count > 0 else { return nil }
            text = String(decoding: buffer.prefix(Int(count)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        } else {
            count = XLookupString(&key, &buffer, Int32(buffer.count), nil, nil)
            text = String(String.UnicodeScalarView(buffer.prefix(Int(count)).map { Unicode.Scalar(UInt8(bitPattern: $0)) }))
        }
        return text.isEmpty ? nil : text
    }

    private func handleButton(_ button: XButtonEvent, device: Int32? = nil) {
        lastInputTime = button.time
        let position = PhysicalPosition(x: button.x, y: button.y)
        let pressed = button.type == ButtonPress
        if pressed { lastButton = button.button }
        let detail = Int32(clamping: button.button)
        if let delta = x11Wheel(detail) {
            if pressed { events(.mouseWheel(delta, position: position)) }
            return
        }
        if pressed {
            dragPress = button
            dragPressDevice = device
        }
        else { clearDragPress(button.button) }
        events(.pointerButton(button: x11Button(detail), state: pressed ? .pressed : .released, position: position))
    }
}

extension X11Window {
    func setBorderlessFullscreen(on monitor: Monitor?) throws {
        guard isAlive else { throw MadoError.eventLoopInactive }
        if let monitor {
            guard x11Monitors(display, screen: screen).contains(monitor) else {
                throw MadoError.operationUnavailable("The monitor is unavailable on this X11 screen")
            }
        }
        try restoreVideoMode()
        if let monitor { setOuterPosition(monitor.position) }
        setFullscreen(true)
    }

    func videoModes(on monitor: Monitor?) -> [X11VideoMode] {
        guard isAlive, let monitor = monitor ?? currentMonitor,
              x11Monitors(display, screen: screen).contains(monitor) else { return [] }
        return queryX11VideoModes(display, displayID: owner.displayID, root: root, monitor: monitor)
    }

    func setExclusiveFullscreen(_ mode: X11VideoMode?) throws {
        guard isAlive else { throw MadoError.eventLoopInactive }
        guard let mode else {
            try restoreVideoMode()
            setFullscreen(false)
            return
        }
        guard mode.displayID == owner.displayID, mode.root == root else {
            throw MadoError.operationUnavailable("The video mode belongs to another X11 screen")
        }
        if previousMode?.crtc != mode.crtc { try restoreVideoMode() }
        guard let current = x11CrtcConfiguration(display, root: root, crtc: mode.crtc),
              owner.reserveMode(crtc: mode.crtc, for: id) else {
            throw MadoError.operationUnavailable("The X11 output cannot change video mode")
        }
        do {
            if current.mode != mode.mode { try current.apply(on: display, mode: mode.mode) }
        } catch {
            if previousMode == nil { owner.releaseMode(crtc: mode.crtc, for: id) }
            throw error
        }
        if previousMode == nil { previousMode = current }
        setOuterPosition(PhysicalPosition(x: current.x, y: current.y))
        setFullscreen(true)
    }

    private func restoreVideoMode() throws {
        guard let previousMode else { return }
        if let current = x11CrtcConfiguration(display, root: root, crtc: previousMode.crtc),
           current.mode != previousMode.mode {
            try previousMode.apply(on: display, mode: previousMode.mode)
        }
        owner.releaseMode(crtc: previousMode.crtc, for: id)
        self.previousMode = nil
    }

    func setIcon(_ icon: WindowImage?) throws {
        guard isAlive else { throw MadoError.eventLoopInactive }
        let property = atom("_NET_WM_ICON")
        guard let icon else { XDeleteProperty(display, id, property); XFlush(display); return }
        let pixels = icon.rgba.count / 4
        guard pixels + 2 <= XExtendedMaxRequestSize(display) - 7 || pixels + 2 <= XMaxRequestSize(display) - 6 else {
            throw MadoError.operationUnavailable("X11 icon exceeds maximum request size")
        }
        var values = [UInt(icon.size.width), UInt(icon.size.height)]
        values.reserveCapacity(pixels + 2)
        for index in stride(from: 0, to: icon.rgba.count, by: 4) {
            let rgba = icon.rgba
            values.append(UInt(rgba[index + 3]) << 24 | UInt(rgba[index]) << 16 | UInt(rgba[index + 1]) << 8 | UInt(rgba[index + 2]))
        }
        setLongProperty(property, type: atom("CARDINAL"), values: values)
        XFlush(display)
    }

    func setResizeIncrements(_ size: SurfaceSize?) {
        guard isAlive else { return }
        attributes.linux.x11ResizeIncrements = size
        applySizeHints()
        XFlush(display)
    }

    func setTheme(_ theme: WindowTheme?) {
        guard isAlive else { return }
        if let theme { setStringProperty("_GTK_THEME_VARIANT", theme == .dark ? "dark" : "light") }
        else { XDeleteProperty(display, id, atom("_GTK_THEME_VARIANT")) }
        XFlush(display)
    }

    var surfacePosition: PhysicalPosition {
        guard isAlive else { return PhysicalPosition(x: 0, y: 0) }
        let extents = property("_NET_FRAME_EXTENTS", type: atom("CARDINAL"))
        guard extents.count >= 4 else { return PhysicalPosition(x: 0, y: 0) }
        return PhysicalPosition(x: Int32(clamping: extents[0]), y: Int32(clamping: extents[2]))
    }

    var outerSize: PhysicalSize {
        let size = surfaceSize
        guard isAlive else { return size }
        let extents = property("_NET_FRAME_EXTENTS", type: atom("CARDINAL"))
        guard extents.count >= 4 else { return size }
        return PhysicalSize(width: UInt32(clamping: UInt64(size.width) + UInt64(UInt32(truncatingIfNeeded: extents[0]))
                                            + UInt64(UInt32(truncatingIfNeeded: extents[1]))),
                            height: UInt32(clamping: UInt64(size.height) + UInt64(UInt32(truncatingIfNeeded: extents[2]))
                                            + UInt64(UInt32(truncatingIfNeeded: extents[3]))))
    }

    func setMinSurfaceSize(_ size: SurfaceSize?) {
        guard isAlive else { return }
        attributes.minSurfaceSize = size
        applySizeHints()
        XFlush(display)
    }

    func setMaxSurfaceSize(_ size: SurfaceSize?) {
        guard isAlive else { return }
        attributes.maxSurfaceSize = size
        applySizeHints()
        XFlush(display)
    }

    func setCursorHitTest(_ enabled: Bool) throws {
        guard isAlive, mado_x11_hit_test(display, id, enabled ? 1 : 0) != 0 else {
            throw MadoError.operationUnavailable("X11 Shape input region")
        }
    }

    func setCursorPosition(_ position: PhysicalPosition) throws {
        guard isAlive else { throw MadoError.eventLoopInactive }
        XWarpPointer(display, 0, id, 0, 0, 0, 0, position.x, position.y)
        XFlush(display)
    }

    func setCursorGrab(_ mode: CursorGrabMode) throws {
        guard isAlive else { throw MadoError.eventLoopInactive }
        guard mode != .locked else { throw MadoError.operationUnavailable("Locked cursor on X11") }
        if mode == .none {
            if cursorGrab == .confined { XUngrabPointer(display, 0); XFlush(display) }
        } else {
            let mask = UInt32(ButtonPressMask | ButtonReleaseMask | PointerMotionMask | EnterWindowMask | LeaveWindowMask)
            let status = XGrabPointer(display, id, 1, mask, GrabModeAsync, GrabModeAsync, id, 0, 0)
            guard status == GrabSuccess else { throw MadoError.systemCall("XGrabPointer", code: UInt32(clamping: status)) }
        }
        cursorGrab = mode
    }

    func startWindowDrag(_ direction: ResizeDirection?) throws {
        guard isVisible else { throw MadoError.operationUnavailable("X11 window move/resize") }
        var rootReturn: UInt = 0, child: UInt = 0, mask: UInt32 = 0
        var x: Int32 = 0, y: Int32 = 0, localX: Int32 = 0, localY: Int32 = 0
        guard XQueryPointer(display, id, &rootReturn, &child, &x, &y, &localX, &localY, &mask) != 0 else {
            throw MadoError.operationUnavailable("X11 root pointer position")
        }
        let edge: Int = switch direction {
        case .northWest: 0
        case .north: 1
        case .northEast: 2
        case .east: 3
        case .southEast: 4
        case .south: 5
        case .southWest: 6
        case .west: 7
        case nil: 8
        }
        XUngrabPointer(display, 0)
        cursorGrab = .none
        mado_x11_send_root(display, root, id, atom("_NET_WM_MOVERESIZE"), Int(x), Int(y), edge, Int(lastButton), 1)
    }

    func showWindowMenu(at position: PhysicalPosition) throws {
        guard isVisible, mado_x11_atom_list_contains(display, root, atom("_NET_SUPPORTED"), atom("_GTK_SHOW_WINDOW_MENU")) != 0 else {
            throw MadoError.operationUnavailable("X11 window manager menu")
        }
        var x: Int32 = 0, y: Int32 = 0, child: UInt = 0
        XTranslateCoordinates(display, id, root, position.x, position.y, &x, &y, &child)
        mado_x11_send_root(display, root, id, atom("_GTK_SHOW_WINDOW_MENU"), 0, Int(x), Int(y), 0, 0)
    }

    func setWindowLevel(_ level: WindowLevel) throws {
        guard isAlive else { throw MadoError.eventLoopInactive }
        self.level = level
        changeState(level == .alwaysOnTop, atom("_NET_WM_STATE_ABOVE"))
        changeState(level == .alwaysOnBottom, atom("_NET_WM_STATE_BELOW"))
    }

    func requestUserAttention(_ attention: UserAttention?) throws {
        guard isAlive else { throw MadoError.eventLoopInactive }
        self.attention = attention != nil
        changeState(attention != nil, atom("_NET_WM_STATE_DEMANDS_ATTENTION"))
    }

    func activate(with token: String?) throws {
        guard isVisible else { throw MadoError.operationUnavailable("X11 window activation") }
        if let token { setStringProperty("_NET_STARTUP_ID", token); completeStartup(token) }
        mado_x11_send_root(display, root, id, atom("_NET_ACTIVE_WINDOW"), 1, Int(truncatingIfNeeded: lastInputTime), 0, 0, 0)
    }

    func requestActivationToken(_ deliver: @escaping (String?) -> Void) throws {
        guard isAlive else { throw MadoError.eventLoopInactive }
        let time = lastInputTime == 0 ? try owner.serverTime() : lastInputTime
        let token = "\(ProcessInfo.processInfo.hostName)-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)_TIME\(time)"
        startupMessage("new: ID=\(quotedStartup(token)) NAME=\(quotedStartup(title)) SCREEN=\(screen)")
        deliver(token)
    }

    private func completeStartup(_ token: String) { startupMessage("remove: ID=\(quotedStartup(token))") }

    private func quotedStartup(_ value: String) -> String {
        let valid = value.replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(valid)\""
    }

    private func startupMessage(_ message: String) {
        let bytes = Array(message.utf8) + [0]
        bytes.withUnsafeBufferPointer {
            mado_x11_startup_message(display, root, atom("_NET_STARTUP_INFO_BEGIN"), atom("_NET_STARTUP_INFO"),
                                     $0.baseAddress, $0.count)
        }
    }

    private func setStringProperty(_ name: String, _ value: String) {
        let bytes = Array(value.utf8)
        XChangeProperty(display, id, atom(name), atom("UTF8_STRING"), 8, PropModeReplace, bytes, Int32(clamping: bytes.count))
    }
}

extension X11Window: NativeWindow {}
#endif
