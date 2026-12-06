#if os(Linux)
import CWayland

final class WaylandSeat {
    private struct Finger {
        let surface: OpaquePointer
        let serial: UInt32
        var x: Int32
        var y: Int32
    }

    let id: UInt32
    private unowned let owner: WaylandEventLoop
    let handle: OpaquePointer
    private(set) var pointer: OpaquePointer?
    private var relativePointer: OpaquePointer?
    private var gestures: WaylandGestures?
    private var tablet: WaylandTabletSeat?
    private var keyboard: OpaquePointer?
    private var touch: OpaquePointer?
    private var keyState: OpaquePointer?
    private let compose = mado_wl_compose_state()
    private var pointerFocus: OpaquePointer?
    private var pointerSerial: UInt32 = 0
    private var cursorSurface: OpaquePointer?
    private var cursorTheme: OpaquePointer?
    private(set) var keyboardFocus: OpaquePointer?
    private var pointerPosition: PhysicalPosition = PhysicalPosition(x: 0, y: 0)
    private var framePosition: (x: Int32, y: Int32) = (0, 0)
    private var fingers: [Int32: Finger] = [:]
    private var modifiers: Modifiers = []
    private var modifierKeys: ModifierKeys = []
    private var lastKeySerial: UInt32?
    private var buttons: [UInt32: UInt32] = [:]
    private var axes: [UInt32: (pixel: Double, steps: Int32?)] = [:]
    private var repeatRate: Int32 = 0
    private var repeatDelay: Int32 = 0
    private var repeatedKey: UInt32?
    private var repeatDeadline: ContinuousClock.Instant?

    init(owner: WaylandEventLoop, handle: OpaquePointer, id: UInt32) {
        self.owner = owner
        self.handle = handle
        self.id = id
        wl_seat_add_listener(handle, seatListener, Unmanaged.passUnretained(self).toOpaque())
    }

    func changeCapabilities(_ capabilities: UInt32) {
        let context = Unmanaged.passUnretained(self).toOpaque()
        if capabilities & UInt32(WL_SEAT_CAPABILITY_POINTER.rawValue) != 0 {
            if pointer == nil, let device = wl_seat_get_pointer(handle) {
                pointer = device
                wl_pointer_add_listener(device, pointerListener, context)
                refreshRelativePointer()
                refreshGestures()
            }
        } else if let pointer {
            owner.pointerDeviceRemoved()
            leavePointer()
            self.pointer = nil
            refreshRelativePointer()
            refreshGestures()
            if wl_proxy_get_version(pointer) >= 3 { wl_pointer_release(pointer) } else { wl_pointer_destroy(pointer) }
        }
        if capabilities & UInt32(WL_SEAT_CAPABILITY_KEYBOARD.rawValue) != 0 {
            if keyboard == nil, let device = wl_seat_get_keyboard(handle) {
                keyboard = device
                wl_keyboard_add_listener(device, keyboardListener, context)
            }
        } else if let keyboard {
            leaveKeyboard()
            if wl_proxy_get_version(keyboard) >= 3 { wl_keyboard_release(keyboard) } else { wl_keyboard_destroy(keyboard) }
            self.keyboard = nil
        }
        if capabilities & UInt32(WL_SEAT_CAPABILITY_TOUCH.rawValue) != 0 {
            if touch == nil, let device = wl_seat_get_touch(handle) {
                touch = device
                wl_touch_add_listener(device, touchListener, context)
            }
        } else if let touch {
            cancelTouch()
            if wl_proxy_get_version(touch) >= 3 { wl_touch_release(touch) } else { wl_touch_destroy(touch) }
            self.touch = nil
        }
    }

    func forgetWindow(_ surface: OpaquePointer) {
        gestures?.forgetWindow(surface)
        tablet?.forgetWindow(surface)
        if pointerFocus == surface { pointerFocus = nil; buttons.removeAll(); axes.removeAll() }
        if keyboardFocus == surface { leaveKeyboard() }
        fingers = fingers.filter { $0.value.surface != surface }
    }

    func forgetFrame(_ surface: OpaquePointer) {
        if pointerFocus == surface { leavePointer() }
    }

    func destroy() {
        changeCapabilities(0)
        tablet?.destroy()
        tablet = nil
        if let keyState { xkb_state_unref(keyState) }
        if let compose { xkb_compose_state_unref(compose) }
        if let cursorSurface { wl_surface_destroy(cursorSurface) }
        if let cursorTheme { wl_cursor_theme_destroy(cursorTheme) }
        keyState = nil
        if wl_proxy_get_version(handle) >= 5 { wl_seat_release(handle) } else { wl_seat_destroy(handle) }
    }

    func enterPointer(_ surface: OpaquePointer?, serial: UInt32, x: Int32, y: Int32) {
        pointerFocus = surface
        pointerSerial = serial
        if let (window, side) = owner.frame(surface) {
            framePosition = (x, y)
            updateFrameCursor(window: window, side: side, x: x, y: y)
            return
        }
        guard let window = owner.window(surface) else { return }
        pointerPosition = position(x, y, window: window)
        updateCursor(for: window)
        window.emit(.pointerEntered(pointerPosition))
    }

    func updateCursor(for window: WaylandWindow) {
        guard pointerFocus == window.surface else { return }
        guard let cursor = window.cursor else { setCursorImage(nil); return }
        let name: String = switch cursor {
        case .arrow: "left_ptr"
        case .text: "xterm"
        case .crosshair: "crosshair"
        case .pointingHand: "hand2"
        case .wait: "watch"
        case .move: "fleur"
        case .notAllowed: "not-allowed"
        case .resizeHorizontal: "sb_h_double_arrow"
        case .resizeVertical: "sb_v_double_arrow"
        }
        setCursorImage(name)
    }

    private func updateFrameCursor(window: WaylandWindow, side: WaylandFrame.Side, x: Int32, y: Int32) {
        let name: String = switch window.frameAction(side, x: x, y: y) {
        case .resize(.north): "top_side"
        case .resize(.northEast): "top_right_corner"
        case .resize(.east): "right_side"
        case .resize(.southEast): "bottom_right_corner"
        case .resize(.south): "bottom_side"
        case .resize(.southWest): "bottom_left_corner"
        case .resize(.west): "left_side"
        case .resize(.northWest): "top_left_corner"
        default: "left_ptr"
        }
        setCursorImage(name)
    }

    private func setCursorImage(_ name: String?) {
        guard let pointer else { return }
        guard let name else { wl_pointer_set_cursor(pointer, pointerSerial, nil, 0, 0); return }
        if cursorTheme == nil, let sharedMemory = owner.sharedMemory {
            cursorTheme = wl_cursor_theme_load(nil, 24, sharedMemory)
        }
        if cursorSurface == nil, let compositor = owner.compositor {
            cursorSurface = wl_compositor_create_surface(compositor)
        }
        guard let cursorTheme, let cursorSurface else { return }
        guard let themeCursor = wl_cursor_theme_get_cursor(cursorTheme, name)
                    ?? wl_cursor_theme_get_cursor(cursorTheme, "left_ptr"), themeCursor.pointee.image_count > 0,
              let image = themeCursor.pointee.images?[0], let buffer = wl_cursor_image_get_buffer(image) else { return }
        wl_pointer_set_cursor(pointer, pointerSerial, cursorSurface, Int32(clamping: image.pointee.hotspot_x),
                              Int32(clamping: image.pointee.hotspot_y))
        wl_surface_attach(cursorSurface, buffer, 0, 0)
        wl_surface_damage(cursorSurface, 0, 0, Int32(clamping: image.pointee.width), Int32(clamping: image.pointee.height))
        wl_surface_commit(cursorSurface)
    }

    func leavePointer() {
        owner.window(pointerFocus)?.emit(.pointerLeft)
        pointerFocus = nil
        buttons.removeAll()
        axes.removeAll()
    }

    func movePointer(_ x: Int32, _ y: Int32) {
        if let (window, side) = owner.frame(pointerFocus) {
            framePosition = (x, y)
            updateFrameCursor(window: window, side: side, x: x, y: y)
            return
        }
        guard let window = owner.window(pointerFocus) else { return }
        pointerPosition = position(x, y, window: window)
        window.emit(.pointerMoved(pointerPosition))
    }

    func pointerButton(_ code: UInt32, _ pressed: Bool, serial: UInt32) {
        owner.recordInput(serial)
        if let (window, side) = owner.frame(pointerFocus) {
            if pressed { window.framePress(side, x: framePosition.x, y: framePosition.y, button: code, seat: handle, serial: serial) }
            return
        }
        buttons[code] = pressed ? serial : nil
        let button: MouseButton = switch code {
        case 0x110: .left
        case 0x111: .right
        case 0x112: .middle
        case 0x113, 0x116: .back
        case 0x114, 0x115: .forward
        default: .other(UInt16(clamping: code))
        }
        owner.window(pointerFocus)?.emit(.pointerButton(button: button, state: pressed ? .pressed : .released,
                                                        position: pointerPosition))
    }

    func scroll(_ axis: UInt32, _ amount: Int32) {
        axes[axis, default: (0, nil)].pixel += Double(amount) / 256
        if let pointer, wl_proxy_get_version(pointer) < 5 { flushAxes() }
    }

    func scrollSteps(_ axis: UInt32, _ steps: Int32) {
        axes[axis, default: (0, nil)].steps = steps
    }

    func flushAxes() {
        let batch = axes
        axes.removeAll()
        guard let window = owner.window(pointerFocus) else { return }
        var pixelX = 0.0, pixelY = 0.0, stepX = 0.0, stepY = 0.0
        for (axis, value) in batch {
            let horizontal = axis == UInt32(WL_POINTER_AXIS_HORIZONTAL_SCROLL.rawValue)
            if let steps = value.steps {
                if horizontal { stepX += Double(steps) } else { stepY -= Double(steps) }
            } else if horizontal { pixelX += value.pixel * window.scaleFactor }
            else { pixelY -= value.pixel * window.scaleFactor }
        }
        if stepX != 0 || stepY != 0 { window.emit(.mouseWheel(.lines(x: stepX, y: stepY), position: pointerPosition)) }
        if pixelX != 0 || pixelY != 0 { window.emit(.mouseWheel(.pixels(x: pixelX, y: pixelY), position: pointerPosition)) }
    }

    func setKeymap(_ format: UInt32, _ fd: Int32, _ size: UInt32) {
        stopRepeat()
        if let compose { xkb_compose_state_reset(compose) }
        if let keyState { xkb_state_unref(keyState) }
        keyState = mado_wl_read_keymap(format, fd, size)
    }

    func enterKeyboard(_ surface: OpaquePointer?) {
        keyboardFocus = surface
        owner.keyboardFocusChanged(surface)
        owner.window(surface)?.emit(.focused(true))
    }

    func leaveKeyboard() {
        if let window = owner.window(keyboardFocus) {
            if !modifiers.isEmpty { window.emit(.modifiersChanged([])) }
            if !modifierKeys.isEmpty { window.emit(.modifierKeysChanged([])) }
            window.emit(.focused(false))
        }
        keyboardFocus = nil
        lastKeySerial = nil
        stopRepeat()
        owner.keyboardFocusChanged(nil)
        modifiers = []
        modifierKeys = []
        if let compose { xkb_compose_state_reset(compose) }
    }

    func key(_ key: UInt32, _ state: UInt32, serial: UInt32) {
        owner.recordInput(serial)
        guard let window = owner.window(keyboardFocus) else { return }
        lastKeySerial = serial
        let pressed = state == UInt32(WL_KEYBOARD_KEY_STATE_PRESSED.rawValue)
        if pressed, repeatRate > 0, let keyState, let map = xkb_state_get_keymap(keyState),
           xkb_keymap_key_repeats(map, key &+ 8) != 0 {
            repeatedKey = key
            repeatDeadline = ContinuousClock.now.advanced(by: .milliseconds(Int(repeatDelay)))
        } else if !pressed && repeatedKey == key { stopRepeat() }
        emitKey(key, pressed: pressed, repeatKey: false, window: window)
    }

    private func emitKey(_ key: UInt32, pressed: Bool, repeatKey: Bool, window: WaylandWindow) {
        let code = key &+ 8
        let symbol = keyState.map { xkb_state_key_get_one_sym($0, code) } ?? key
        let base = keyState.map { mado_wl_unmodified_keysym($0, code) }
        if linuxUpdateModifierKeys(&modifierKeys, code: key, pressed: pressed) { window.emit(.modifierKeysChanged(modifierKeys)) }
        let allText = pressed ? keyText(code: code, symbol: symbol, useCompose: !window.imeEnabled) : nil
        let text = linuxKeyText(allText)
        window.emit(.keyboardInput(linuxKeyEvent(symbol: symbol, base: base, scanCode: key, evdev: key,
                                                pressed: pressed, repeated: repeatKey, modifiers: modifiers,
                                                modifierKeys: modifierKeys, text: text, allText: allText)))
        if pressed && allText == "\u{8}" && evdevKeyCode(key) == "Backspace" {
            window.emit(.textInput("\u{8}"))
        } else if let text {
            window.emit(.textInput(text))
        }
    }

    private func keyText(code: UInt32, symbol: UInt32, useCompose: Bool) -> String? {
        guard let keyState else { return nil }
        if useCompose, let compose, xkb_compose_state_feed(compose, symbol) == XKB_COMPOSE_FEED_ACCEPTED {
            switch xkb_compose_state_get_status(compose) {
            case XKB_COMPOSE_COMPOSING: return nil
            case XKB_COMPOSE_CANCELLED:
                xkb_compose_state_reset(compose)
                return nil
            case XKB_COMPOSE_COMPOSED:
                let result = readKeyText { xkb_compose_state_get_utf8(compose, $0, $1) }
                xkb_compose_state_reset(compose)
                return result
            default: break
            }
        }
        return readKeyText { xkb_state_key_get_utf8(keyState, code, $0, $1) }
    }

    private func readKeyText(_ read: (UnsafeMutablePointer<CChar>?, Int) -> Int32) -> String? {
        let count = read(nil, 0)
        guard count > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(count) + 1)
        guard read(&buffer, buffer.count) == count else { return nil }
        return String(decoding: buffer.prefix(Int(count)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    func setRepeat(rate: Int32, delay: Int32) {
        repeatRate = max(0, rate)
        repeatDelay = max(0, delay)
        if repeatRate == 0 { stopRepeat() }
    }

    var timeUntilRepeat: Duration? { repeatDeadline.map { max(.zero, ContinuousClock.now.duration(to: $0)) } }

    func emitRepeatIfReady() {
        let now = ContinuousClock.now
        guard let repeatDeadline, now >= repeatDeadline, let repeatedKey, repeatRate > 0,
              let window = owner.window(keyboardFocus) else { return }
        self.repeatDeadline = now.advanced(by: .nanoseconds(1_000_000_000 / Int64(repeatRate)))
        emitKey(repeatedKey, pressed: true, repeatKey: true, window: window)
    }

    private func stopRepeat() { repeatedKey = nil; repeatDeadline = nil }

    func actionSerial(for surface: OpaquePointer) -> UInt32? {
        if pointerFocus == surface, let serial = buttons.values.first { return serial }
        return fingers.values.first { $0.surface == surface }?.serial
    }

    func latestActivationSerial(for surface: OpaquePointer) -> UInt32? {
        actionSerial(for: surface) ?? (keyboardFocus == surface ? lastKeySerial : nil)
    }

    func refreshRelativePointer() {
        if let relativePointer { zwp_relative_pointer_v1_destroy(relativePointer); self.relativePointer = nil }
        guard owner.receivesDeviceEvents, let pointer, let manager = owner.protocolObject("zwp_relative_pointer_manager_v1"),
              let relative = zwp_relative_pointer_manager_v1_get_relative_pointer(manager, pointer) else { return }
        relativePointer = relative
        zwp_relative_pointer_v1_add_listener(relative, relativeListener, Unmanaged.passUnretained(self).toOpaque())
    }

    func refreshGestures() {
        gestures?.destroy()
        gestures = nil
        if let pointer, let manager = owner.protocolObject("zwp_pointer_gestures_v1") {
            gestures = WaylandGestures(owner: owner, manager: manager, pointer: pointer)
        }
    }

    func refreshTablet() {
        if let manager = owner.protocolObject("zwp_tablet_manager_v2") {
            if tablet == nil { tablet = WaylandTabletSeat(owner: owner, manager: manager, seat: handle) }
        } else {
            tablet?.destroy()
            tablet = nil
        }
    }

    func relativeMotion(_ x: Int32, _ y: Int32) {
        guard pointerFocus != nil else { return }
        owner.relativeMotion(x: Double(x) / 256, y: Double(y) / 256, seat: id)
    }

    func changeModifiers(_ depressed: UInt32, _ latched: UInt32, _ locked: UInt32, _ group: UInt32) {
        guard let keyState else { return }
        xkb_state_update_mask(keyState, depressed, latched, locked, 0, 0, group)
        let next = Modifiers(rawValue: UInt8(truncatingIfNeeded: mado_wl_key_modifiers(keyState)))
        if next != modifiers {
            modifiers = next
            owner.window(keyboardFocus)?.emit(.modifiersChanged(next))
        }
    }

    func touchDown(_ id: Int32, _ surface: OpaquePointer?, _ x: Int32, _ y: Int32, serial: UInt32) {
        guard let surface else { return }
        owner.recordInput(serial)
        let finger = Finger(surface: surface, serial: serial, x: x, y: y)
        fingers[id] = finger
        emitFinger(id, finger, phase: .started)
    }

    func moveTouch(_ id: Int32, _ x: Int32, _ y: Int32) {
        guard var finger = fingers[id] else { return }
        finger.x = x
        finger.y = y
        fingers[id] = finger
        emitFinger(id, finger, phase: .moved)
    }

    func touchUp(_ id: Int32) {
        if let finger = fingers.removeValue(forKey: id) { emitFinger(id, finger, phase: .ended) }
    }

    func cancelTouch() {
        for (id, finger) in fingers { emitFinger(id, finger, phase: .cancelled) }
        fingers.removeAll()
    }

    private func emitFinger(_ id: Int32, _ finger: Finger, phase: TouchPhase) {
        guard let window = owner.window(finger.surface) else { return }
        window.emit(.touch(TouchEvent(id: UInt64(UInt32(bitPattern: id)), phase: phase,
                                     position: position(finger.x, finger.y, window: window), pressure: nil)))
    }

    private func position(_ x: Int32, _ y: Int32, window: WaylandWindow) -> PhysicalPosition {
        let scale = window.scaleFactor / 256
        return PhysicalPosition(x: Int32(clamping: Int64((Double(x) * scale).rounded())),
                                y: Int32(clamping: Int64((Double(y) * scale).rounded())))
    }
}

private func withSeat(_ context: UnsafeMutableRawPointer?, _ action: (WaylandSeat) -> Void) {
    guard let context else { return }
    let seat = Unmanaged<WaylandSeat>.fromOpaque(context).takeUnretainedValue()
    action(seat)
}

nonisolated(unsafe) private let seatListener = waylandListener(wl_seat_listener(
    capabilities: { context, _, capabilities in withSeat(context) { $0.changeCapabilities(capabilities) } },
    name: { _, _, _ in }
))

nonisolated(unsafe) private let pointerListener = {
    var callbacks = wl_pointer_listener()
    callbacks.enter = { context, _, serial, surface, x, y in
        let address = surface.map { UInt(bitPattern: $0) } ?? 0
        withSeat(context) { $0.enterPointer(OpaquePointer(bitPattern: address), serial: serial, x: x, y: y) }
    }
    callbacks.leave = { context, _, _, _ in withSeat(context) { $0.leavePointer() } }
    callbacks.motion = { context, _, _, x, y in withSeat(context) { $0.movePointer(x, y) } }
    callbacks.button = { context, _, serial, _, key, state in
        withSeat(context) { $0.pointerButton(key, state != 0, serial: serial) }
    }
    callbacks.axis = { context, _, _, axis, amount in withSeat(context) { $0.scroll(axis, amount) } }
    callbacks.frame = { context, _ in withSeat(context) { $0.flushAxes() } }
    callbacks.axis_source = { _, _, _ in }
    callbacks.axis_stop = { _, _, _, _ in }
    callbacks.axis_discrete = { context, _, axis, steps in withSeat(context) { $0.scrollSteps(axis, steps) } }
    return waylandListener(callbacks)
}()

nonisolated(unsafe) private let keyboardListener = {
    var callbacks = wl_keyboard_listener()
    callbacks.keymap = { context, _, format, fd, size in withSeat(context) { $0.setKeymap(format, fd, size) } }
    callbacks.enter = { context, _, _, surface, _ in
        let address = surface.map { UInt(bitPattern: $0) } ?? 0
        withSeat(context) { $0.enterKeyboard(OpaquePointer(bitPattern: address)) }
    }
    callbacks.leave = { context, _, _, _ in withSeat(context) { $0.leaveKeyboard() } }
    callbacks.key = { context, _, serial, _, key, state in withSeat(context) { $0.key(key, state, serial: serial) } }
    callbacks.modifiers = { context, _, _, depressed, latched, locked, group in
        withSeat(context) { $0.changeModifiers(depressed, latched, locked, group) }
    }
    callbacks.repeat_info = { context, _, rate, delay in withSeat(context) { $0.setRepeat(rate: rate, delay: delay) } }
    return waylandListener(callbacks)
}()

nonisolated(unsafe) private let relativeListener = waylandListener(zwp_relative_pointer_v1_listener(
    relative_motion: { context, _, _, _, _, _, x, y in withSeat(context) { $0.relativeMotion(x, y) } }
))

nonisolated(unsafe) private let touchListener = {
    var callbacks = wl_touch_listener()
    callbacks.down = { context, _, serial, _, surface, id, x, y in
        let address = surface.map { UInt(bitPattern: $0) } ?? 0
        withSeat(context) { $0.touchDown(id, OpaquePointer(bitPattern: address), x, y, serial: serial) }
    }
    callbacks.up = { context, _, _, _, id in withSeat(context) { $0.touchUp(id) } }
    callbacks.motion = { context, _, _, id, x, y in withSeat(context) { $0.moveTouch(id, x, y) } }
    callbacks.frame = { _, _ in }
    callbacks.cancel = { context, _ in withSeat(context) { $0.cancelTouch() } }
    return waylandListener(callbacks)
}()
#endif
