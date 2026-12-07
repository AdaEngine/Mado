#if os(Android)
import CMadoAndroid

@MainActor
final class AndroidWindow: NativeWindow {
    private weak var owner: AndroidEventLoop?
    private let events: (WindowEvent) -> Void
    private var lastSize: PhysicalSize?
    private var lastScale: Double?
    private var modifiers: Modifiers = []
    private var imeEnabled = false
    private var hasPreedit = false
    private(set) var isFullscreen = false

    init(owner: AndroidEventLoop, events: @escaping (WindowEvent) -> Void) {
        self.owner = owner
        self.events = events
    }

    var nativeHandle: NativeWindowHandle? {
        owner?.surface.map { .android(UnsafeMutableRawPointer($0)) }
    }
    var surfaceSize: PhysicalSize { owner?.size ?? PhysicalSize(width: 0, height: 0) }
    var outerPosition: PhysicalPosition { PhysicalPosition(x: 0, y: 0) }
    var scaleFactor: Double { owner?.scale ?? 1 }
    var isVisible: Bool { owner?.foreground == true && nativeHandle != nil }
    var isMaximized: Bool { false }
    var isMinimized: Bool { false }
    var currentMonitor: Monitor? { owner?.availableMonitors().first }

    func setTitle(_ title: String) {
        guard let owner else { return }
        Array(title.utf16).withUnsafeBufferPointer {
            mado_android_title(owner.activity, $0.baseAddress, Int32(clamping: $0.count))
        }
    }

    func setVisible(_ visible: Bool) {}
    func setResizable(_ resizable: Bool) {}
    func setDecorations(_ decorated: Bool) {}
    func setMaximized(_ maximized: Bool) {}
    func setMinimized(_ minimized: Bool) {}
    func setCursor(_ icon: CursorIcon?) {}
    func setOuterPosition(_ position: PhysicalPosition) {}
    func requestSurfaceSize(_ size: SurfaceSize) {}

    func setIMEEnabled(_ enabled: Bool) throws {
        guard let owner, owner.hasIMEBridge, mado_android_ime_enable(owner.activity, enabled ? 1 : 0) == 0 else {
            throw MadoError.operationUnavailable("Android MadoActivity IME bridge")
        }
        if imeEnabled != enabled {
            imeEnabled = enabled
            clearPreedit()
            emit(.ime(enabled ? .enabled : .disabled))
        }
    }

    func setIMECursorArea(position: PhysicalPosition, size: PhysicalSize) throws {
        guard let owner, owner.hasIMEBridge,
              mado_android_ime_area(owner.activity, position.x, position.y,
                                    Int32(clamping: size.width), Int32(clamping: size.height)) == 0 else {
            throw MadoError.operationUnavailable("Android IME cursor area")
        }
    }

    func setIMESurroundingText(_ context: IMESurroundingText) throws {
        guard let owner, owner.hasIMEBridge else { throw MadoError.operationUnavailable("Android IME surrounding text") }
        let selection = context.utf16Selection
        let result = Array(context.text.utf16).withUnsafeBufferPointer {
            mado_android_ime_context(owner.activity, $0.baseAddress, Int32(clamping: $0.count),
                                     Int32(clamping: selection.lowerBound), Int32(clamping: selection.upperBound))
        }
        guard result == 0 else { throw MadoError.operationUnavailable("Android IME surrounding text") }
    }

    func handleIME(_ kind: Int32, text: String, first: Int, last: Int) {
        guard imeEnabled else { return }
        switch kind {
        case 1:
            var selection: Range<Int>?
            if let lower = text.imeUTF8Offset(fromUTF16: first), let upper = text.imeUTF8Offset(fromUTF16: last),
               lower <= upper { selection = lower..<upper }
            hasPreedit = !text.isEmpty
            emit(.ime(.preedit(text, cursor: selection)))
        case 2:
            clearPreedit()
            if !text.isEmpty { emit(.ime(.commit(text))) }
        case 3:
            emit(.ime(.deleteSurrounding(beforeBytes: first, afterBytes: last)))
        default: break
        }
    }

    private func clearPreedit() {
        guard hasPreedit else { return }
        hasPreedit = false
        emit(.ime(.preedit("", cursor: nil)))
    }

    func setFullscreen(_ fullscreen: Bool) {
        guard let owner else { return }
        let flag = UInt32(AWINDOW_FLAG_FULLSCREEN)
        ANativeActivity_setWindowFlags(owner.activity, fullscreen ? flag : 0, fullscreen ? 0 : flag)
        isFullscreen = fullscreen
    }

    func requestRedraw() { if nativeHandle != nil { emit(.redrawRequested) } }
    func requestClose() { if owner != nil { emit(.closeRequested) } }
    func receiveFiles(_ paths: [String]) { emit(.filesDropped(paths)) }

    func destroy() {
        guard let owner else { return }
        if imeEnabled { try? setIMEEnabled(false) }
        emit(.destroyed)
        self.owner = nil
        owner.dropWindow()
    }

    func publishGeometry() {
        if scaleFactor != lastScale {
            if lastScale != nil { emit(.scaleFactorChanged(scaleFactor)) }
            lastScale = scaleFactor
        }
        if surfaceSize != lastSize {
            lastSize = surfaceSize
            emit(.surfaceResized(surfaceSize))
        }
    }

    func setFocus(_ focused: Bool) {
        if !focused { updateModifiers([]) }
        emit(.focused(focused))
    }

    func handleInput(_ input: OpaquePointer) -> Bool {
        switch Int(AInputEvent_getType(input)) {
        case AINPUT_EVENT_TYPE_KEY: return handleKey(input)
        case AINPUT_EVENT_TYPE_MOTION: return handleMotion(input)
        default: return false
        }
    }

    private func handleKey(_ input: OpaquePointer) -> Bool {
        let key = AKeyEvent_getKeyCode(input)
        let action = AKeyEvent_getAction(input)
        guard action == AKEY_EVENT_ACTION_DOWN || action == AKEY_EVENT_ACTION_UP else { return false }
        if key == AKEYCODE_BACK {
            if action == AKEY_EVENT_ACTION_UP { requestClose() }
            return true
        }
        let state = AKeyEvent_getMetaState(input)
        var nextModifiers: Modifiers = []
        if Int(state) & AMETA_SHIFT_ON != 0 { nextModifiers.insert(.shift) }
        if Int(state) & AMETA_CTRL_ON != 0 { nextModifiers.insert(.control) }
        if Int(state) & AMETA_ALT_ON != 0 { nextModifiers.insert(.alt) }
        if Int(state) & AMETA_META_ON != 0 { nextModifiers.insert(.system) }
        if Int(state) & AMETA_CAPS_LOCK_ON != 0 { nextModifiers.insert(.capsLock) }
        updateModifiers(nextModifiers)
        let pressed = action == AKEY_EVENT_ACTION_DOWN
        let scanCode = UInt32(clamping: AKeyEvent_getScanCode(input))
        emit(.keyboardInput(KeyEvent(nativeKeyCode: UInt32(clamping: key),
                                     scanCode: scanCode,
                                     state: pressed ? .pressed : .released,
                                     isRepeat: pressed && AKeyEvent_getRepeatCount(input) > 0,
                                     modifiers: modifiers, code: evdevKeyCode(scanCode))))
        if pressed && key == AKEYCODE_DEL {
            emit(.textInput("\u{8}"))
        } else if pressed, let owner {
            let value = mado_android_key_character(owner.activity, AInputEvent_getDeviceId(input), key, state)
            if value >= 32, let scalar = Unicode.Scalar(UInt32(value)), scalar.properties.generalCategory != .control {
                emit(.textInput(String(scalar)))
            }
        }
        return key != AKEYCODE_VOLUME_UP && key != AKEYCODE_VOLUME_DOWN && key != AKEYCODE_POWER
    }

    private func handleMotion(_ input: OpaquePointer) -> Bool {
        let action = Int(AMotionEvent_getAction(input))
        let masked = action & AMOTION_EVENT_ACTION_MASK
        let count = Int(AMotionEvent_getPointerCount(input))
        if UInt32(bitPattern: AInputEvent_getSource(input)) & AINPUT_SOURCE_MOUSE == AINPUT_SOURCE_MOUSE, count > 0 {
            let point = position(input, at: 0)
            switch masked {
            case AMOTION_EVENT_ACTION_HOVER_ENTER: emit(.pointerEntered(point))
            case AMOTION_EVENT_ACTION_HOVER_EXIT: emit(.pointerLeft)
            case AMOTION_EVENT_ACTION_MOVE, AMOTION_EVENT_ACTION_HOVER_MOVE: emit(.pointerMoved(point))
            case AMOTION_EVENT_ACTION_SCROLL:
                let x = Double(AMotionEvent_getAxisValue(input, Int32(AMOTION_EVENT_AXIS_HSCROLL), 0))
                let y = Double(AMotionEvent_getAxisValue(input, Int32(AMOTION_EVENT_AXIS_VSCROLL), 0))
                emit(.mouseWheel(.lines(x: x, y: y), position: point))
            case AMOTION_EVENT_ACTION_DOWN, AMOTION_EVENT_ACTION_UP:
                emit(.pointerButton(button: .left, state: masked == AMOTION_EVENT_ACTION_DOWN ? .pressed : .released,
                                    position: point))
            default: return false
            }
            return true
        }

        let phase: TouchPhase
        switch masked {
        case AMOTION_EVENT_ACTION_DOWN, AMOTION_EVENT_ACTION_POINTER_DOWN: phase = .started
        case AMOTION_EVENT_ACTION_MOVE: phase = .moved
        case AMOTION_EVENT_ACTION_UP, AMOTION_EVENT_ACTION_POINTER_UP: phase = .ended
        case AMOTION_EVENT_ACTION_CANCEL: phase = .cancelled
        default: return false
        }
        let changed = (action & AMOTION_EVENT_ACTION_POINTER_INDEX_MASK) >> AMOTION_EVENT_ACTION_POINTER_INDEX_SHIFT
        for index in 0..<count where phase == .moved || phase == .cancelled || index == changed {
            emit(.touch(TouchEvent(id: UInt64(clamping: AMotionEvent_getPointerId(input, index)),
                                   phase: phase, position: position(input, at: index),
                                   pressure: Double(AMotionEvent_getPressure(input, index)))))
        }
        return true
    }

    private func position(_ input: OpaquePointer, at index: Int) -> PhysicalPosition {
        PhysicalPosition(x: Int32(AMotionEvent_getX(input, index)), y: Int32(AMotionEvent_getY(input, index)))
    }

    private func updateModifiers(_ next: Modifiers) {
        if modifiers != next { modifiers = next; emit(.modifiersChanged(next)) }
    }

    private func emit(_ event: WindowEvent) {
        events(event)
        owner?.scheduleStep(after: .zero)
    }
}
#endif
