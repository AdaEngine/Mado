#if os(WASI)
import CWeb

@MainActor
final class WebWindow: NativeWindow {
    private enum Command: Int32 {
        case visible = 1, resizable, decorations, maximize, minimize, fullscreen, cursor, move, resize, redraw, destroy
        case minimum, maximum
        case imeEnabled, imeCursorArea, pointerLock
    }

    let id: UInt32
    private let events: (WindowEvent) -> Void
    private let onDestroy: () -> Void
    private var isAlive = true
    private(set) var surfaceSize: PhysicalSize
    private(set) var outerPosition: PhysicalPosition
    private(set) var scaleFactor: Double
    private(set) var isVisible: Bool
    private(set) var isMaximized = false
    private(set) var isMinimized = false
    private(set) var isFullscreen = false
    private var modifiers: Modifiers = []
    private var imeEnabled = false

    init(id: UInt32, attributes: WindowAttributes, events: @escaping (WindowEvent) -> Void, onDestroy: @escaping () -> Void) {
        self.id = id
        self.events = events
        self.onDestroy = onDestroy
        scaleFactor = webScreen(0)
        surfaceSize = attributes.surfaceSize.physical(at: scaleFactor)
        outerPosition = attributes.position ?? PhysicalPosition(x: 0, y: 0)
        isVisible = attributes.isVisible
    }

    func open(_ attributes: WindowAttributes) {
        let logical = surfaceSize.logical(at: scaleFactor)
        webCreate(id, logical.width, logical.height, isVisible ? 1 : 0,
                  attributes.isResizable ? 1 : 0, attributes.hasDecorations ? 1 : 0)
        if let position = attributes.position { setOuterPosition(position) }
        if let minimum = attributes.minSurfaceSize { setLimit(.minimum, size: minimum) }
        if let maximum = attributes.maxSurfaceSize { setLimit(.maximum, size: maximum) }
        setTitle(attributes.title)
        if attributes.isMaximized { setMaximized(true) }
        if attributes.isFullscreen { setFullscreen(true) }
        emit(.surfaceResized(surfaceSize))
    }

    var nativeHandle: NativeWindowHandle? { isAlive ? .web(canvasID: id) : nil }
    var currentMonitor: Monitor? { isAlive ? WebEventLoop.current?.availableMonitors().first : nil }

    func setTitle(_ title: String) {
        guard isAlive else { return }
        Array(title.utf8).withUnsafeBufferPointer { webTitle(id, $0.baseAddress, $0.count) }
    }

    func setVisible(_ visible: Bool) {
        guard isAlive else { return }
        isVisible = visible
        command(.visible, visible ? 1 : 0)
    }

    func setResizable(_ resizable: Bool) { command(.resizable, resizable ? 1 : 0) }
    func setDecorations(_ decorated: Bool) { command(.decorations, decorated ? 1 : 0) }

    func setMaximized(_ maximized: Bool) {
        guard isAlive else { return }
        isMaximized = maximized
        command(.maximize, maximized ? 1 : 0)
    }

    func setMinimized(_ minimized: Bool) {
        guard isAlive else { return }
        isMinimized = minimized
        command(.minimize, minimized ? 1 : 0)
    }

    func setFullscreen(_ fullscreen: Bool) { command(.fullscreen, fullscreen ? 1 : 0) }

    func setCursor(_ icon: CursorIcon?) {
        let cursor = switch icon {
        case .arrow: 0
        case .text: 1
        case .crosshair: 2
        case .pointingHand: 3
        case .wait: 4
        case .move: 5
        case .notAllowed: 6
        case .resizeHorizontal: 7
        case .resizeVertical: 8
        case nil: 9
        }
        command(.cursor, Double(cursor))
    }

    func setIMEEnabled(_ enabled: Bool) throws {
        guard isAlive else { throw MadoError.operationUnavailable("IME on a closed window") }
        guard imeEnabled != enabled else { return }
        imeEnabled = enabled
        command(.imeEnabled, enabled ? 1 : 0)
        emit(.ime(enabled ? .enabled : .disabled))
    }

    func setIMECursorArea(position: PhysicalPosition, size: PhysicalSize) throws {
        guard isAlive else { throw MadoError.operationUnavailable("IME cursor area on a closed window") }
        let bottom = Int64(position.y) + Int64(size.height)
        command(.imeCursorArea, Double(position.x) / scaleFactor, Double(bottom) / scaleFactor)
    }

    func setOuterPosition(_ position: PhysicalPosition) {
        command(.move, Double(position.x) / scaleFactor, Double(position.y) / scaleFactor)
    }

    func requestSurfaceSize(_ size: SurfaceSize) { setLimit(.resize, size: size) }
    func requestRedraw() { command(.redraw) }
    func setPointerLocked(_ locked: Bool) { command(.pointerLock, locked ? 1 : 0) }
    func requestClose() { if isAlive { emit(.closeRequested) } }
    func filesDropped(_ names: [String]) { if isAlive { emit(.filesDropped(names)) } }

    func destroy() {
        guard isAlive else { return }
        command(.destroy)
        isAlive = false
        onDestroy()
        emit(.destroyed)
    }

    private func setLimit(_ command: Command, size: SurfaceSize) {
        let logical = size.physical(at: scaleFactor).logical(at: scaleFactor)
        self.command(command, logical.width, logical.height)
    }

    private func command(_ kind: Command, _ first: Double = 0, _ second: Double = 0) {
        if isAlive { webCommand(id, kind.rawValue, first, second) }
    }

    private func emit(_ event: WindowEvent) {
        events(event)
        webSchedule(0)
    }

    func handle(_ kind: Int32, _ a: Int32, _ b: Int32, _ c: Int32, _ d: Int32, _ x: Double, _ y: Double) {
        let point = PhysicalPosition(x: a, y: b)
        switch kind {
        case 1:
            if x != scaleFactor && x.isFinite && x > 0 {
                scaleFactor = x
                emit(.scaleFactorChanged(x))
            }
            let size = PhysicalSize(width: UInt32(clamping: a), height: UInt32(clamping: b))
            if size != surfaceSize { surfaceSize = size; emit(.surfaceResized(size)) }
        case 2:
            if point != outerPosition { outerPosition = point; emit(.moved(point)) }
        case 3:
            if a == 0 { updateModifiers([]) }
            emit(.focused(a != 0))
        case 4: requestClose()
        case 5: emit(.redrawRequested)
        case 6: emit(.pointerEntered(point))
        case 7: emit(.pointerMoved(point))
        case 8: emit(.pointerLeft)
        case 9:
            let button: MouseButton = switch c {
            case 0: .left
            case 1: .middle
            case 2: .right
            case 3: .back
            case 4: .forward
            default: .other(UInt16(clamping: c))
            }
            emit(.pointerButton(button: button, state: d != 0 ? .pressed : .released, position: point))
        case 10:
            let delta: MouseScrollDelta = c == 0 ? .pixels(x: x, y: y) : .lines(x: x, y: y)
            emit(.mouseWheel(delta, position: point))
        case 11:
            let phase: TouchPhase = switch d {
            case 0: .started
            case 1: .moved
            case 2: .ended
            default: .cancelled
            }
            emit(.touch(TouchEvent(id: UInt64(UInt32(bitPattern: c)), phase: phase, position: point, pressure: x)))
        case 12: isFullscreen = a != 0
        case 13: emit(.pointerLockChanged(a != 0))
        case 14: emit(.relativePointerMotion(x: x, y: y))
        case 15: emit(.webCanvasDetached)
        case 16: emit(.occluded(a != 0))
        default: break
        }
    }

    func handleKey(_ nativeCode: UInt32, _ flags: UInt32, _ mods: UInt32, _ fields: [String]) {
        let state = Modifiers(rawValue: UInt8(truncatingIfNeeded: mods))
        updateModifiers(state)
        let pressed = flags & 1 != 0
        emit(.keyboardInput(KeyEvent(nativeKeyCode: nativeCode, scanCode: 0,
                                     state: pressed ? .pressed : .released, isRepeat: flags & 2 != 0,
                                     modifiers: state, key: fields.first, code: fields.dropFirst().first)))
        if let text = fields.dropFirst(2).first, !text.isEmpty { emit(.textInput(text)) }
    }

    func handleText(_ kind: Int32, _ text: String) {
        guard imeEnabled else { return }
        switch kind {
        case 0: if !text.isEmpty { emit(.textInput(text)) }
        case 1: emit(.ime(.preedit(text, cursor: nil)))
        case 2: if !text.isEmpty { emit(.ime(.commit(text))) }
        default: break
        }
    }

    private func updateModifiers(_ next: Modifiers) {
        if next != modifiers { modifiers = next; emit(.modifiersChanged(next)) }
    }
}

public extension Window {
    /// Requests browser pointer lock. Observe `pointerLockChanged` to learn the result.
    func setWebPointerLocked(_ locked: Bool) {
        (native as? WebWindow)?.setPointerLocked(locked)
    }
}
#endif
