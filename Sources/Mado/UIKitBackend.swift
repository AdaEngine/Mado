#if os(iOS) || os(visionOS)
import UIKit
import Foundation

// UIKit owns the main run loop. All callbacks and window objects stay on the main actor.
@MainActor
final class UIKitEventLoop: HostedNativeEventLoop {
    private static weak var current: UIKitEventLoop?
    private var session: EventLoopSession?
    private var scene: UIWindowScene?
    private var windows: [UIKitWindow] = []
    private var timer: Timer?
    private var generation = 0
    private var wakePending = false
    private var ended = false
    private var sceneActive = false
    private var sceneOccluded = false
    private var isStepping = false
    private var pendingLifecycle: [(UIKitEventLoop) -> Void] = []
    let defersSurfaceCreation = true

    var proxy: EventLoopProxy {
        EventLoopProxy { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.ended else { return }
                self.wakePending = true
                self.scheduleStep(after: .zero)
            }
        }
    }
    func begin() throws {
        guard Self.current == nil else { throw MadoError.eventLoopAlreadyRunning }
        ended = false
        Self.current = self
    }
    func end() {
        ended = true
        generation += 1
        timer?.invalidate()
        timer = nil
        let closing = windows
        windows.removeAll()
        pendingLifecycle.removeAll()
        session = nil
        scene = nil
        sceneActive = false
        sceneOccluded = false
        wakePending = false
        closing.forEach { $0.destroy() }
        if Self.current === self { Self.current = nil }
    }
    func attach(_ session: EventLoopSession) { self.session = session }
    func runApplication() throws {
        guard Self.current === self else { throw MadoError.eventLoopInactive }
        _ = UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(MadoUIKitApplicationDelegate.self))
    }
    func scheduleStep(after delay: Duration?) {
        generation += 1
        let token = generation
        timer?.invalidate()
        timer = nil
        guard let delay, !ended else { return }
        let components = delay.components
        let seconds = max(0, Double(components.seconds) + Double(components.attoseconds) / 1e18)
        let t = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.ended, self.generation == token else { return }
                self.timer = nil
                self.step()
            }
        }
        timer = t
        RunLoop.main.add(t, forMode: .common)
    }
    private func enqueueLifecycle(_ action: @escaping (UIKitEventLoop) -> Void) {
        guard !ended else { return }
        pendingLifecycle.append(action)
        scheduleStep(after: .zero)
    }

    private func step() {
        guard !isStepping, !ended else { return }
        isStepping = true
        defer {
            isStepping = false
            if !pendingLifecycle.isEmpty { scheduleStep(after: .zero) }
        }
        // Drain a snapshot so UIKit callbacks raised by an application handler cannot
        // recursively enter that handler or mutate the current lifecycle batch.
        let lifecycle = pendingLifecycle
        pendingLifecycle.removeAll()
        for action in lifecycle {
            guard !ended else { break }
            action(self)
        }
        if !ended { session?.stepFromHost(self) }
    }

    func wait(timeout: Duration?) throws { throw MadoError.operationUnavailable("UIKit is host-driven") }
    func pumpEvents() -> Bool { !ended }
    func takeWakeUp() -> Bool { let value = wakePending; wakePending = false; return value }
    func availableMonitors() -> [Monitor] {
        #if os(visionOS)
        return [] // An application window has no associated physical display.
        #else
        return UIScreen.screens.enumerated().map { index, screen in
            let scale = Double(screen.scale)
            return Monitor(name: index == 0 ? "Main Screen" : "Screen \(index + 1)",
                position: PhysicalPosition(x: 0, y: 0),
                size: LogicalSize(width: screen.bounds.width, height: screen.bounds.height).physical(at: scale),
                scaleFactor: scale, refreshRateMillihertz: UInt32(screen.maximumFramesPerSecond * 1000), isPrimary: index == 0)
        }
        #endif
    }
    func setClipboardText(_ text: String) throws { UIPasteboard.general.string = text }
    func requestClipboardText(_ reply: @escaping ClipboardReply) { reply(.success(UIPasteboard.general.string)); scheduleStep(after: .zero) }
    func createWindow(_ attributes: WindowAttributes, events: @escaping (WindowEvent) -> Void) throws -> any NativeWindow {
        guard !ended, let scene else { throw MadoError.operationUnavailable("No active UIKit window scene") }
        windows.removeAll { $0.nativeHandle == nil }
        let window = UIKitWindow(scene: scene, attributes: attributes, events: events) { [weak self] in self?.scheduleStep(after: .zero) }
        windows.append(window)
        window.updateScene(active: sceneActive, occluded: sceneOccluded)
        return window
    }
    fileprivate static func connected(_ scene: UIWindowScene) {
        #if os(iOS)
        guard scene.session.role == .windowApplication else { return }
        #endif
        current?.enqueueLifecycle { backend in
            guard backend.scene == nil else { return }
            backend.scene = scene
            backend.sceneOccluded = scene.activationState == .background
            backend.session?.surfaceAvailabilityChanged(true)
            if scene.activationState == .foregroundActive { backend.setActivity(true) }
        }
    }
    fileprivate static func disconnected(_ scene: UIScene) {
        current?.enqueueLifecycle { backend in
            guard backend.scene === scene else { return }
            // Block creation before invoking destroySurfaces; existing views are still valid.
            backend.scene = nil
            let closing = backend.windows
            backend.windows.removeAll()
            closing.forEach { $0.updateScene(active: false, occluded: true) }
            backend.setActivity(false)
            backend.sceneOccluded = false
            backend.session?.surfaceAvailabilityChanged(false)
            closing.forEach { $0.destroy() }
        }
    }
    fileprivate static func activity(_ scene: UIScene, active: Bool) {
        current?.enqueueLifecycle { backend in
            guard backend.scene === scene else { return }
            backend.setActivity(active)
        }
    }
    private func setActivity(_ active: Bool) {
        guard sceneActive != active else { return }
        sceneActive = active
        updateWindows()
        session?.activityChanged(active)
    }
    fileprivate static func occluded(_ scene: UIScene, hidden: Bool) {
        current?.enqueueLifecycle { backend in
            guard backend.scene === scene, backend.sceneOccluded != hidden else { return }
            backend.sceneOccluded = hidden
            backend.updateWindows()
        }
    }
    private func updateWindows() {
        for window in windows { window.updateScene(active: sceneActive, occluded: sceneOccluded) }
    }
    fileprivate static func terminate() {
        guard let backend = current, !backend.ended else { return }
        if backend.isStepping {
            backend.enqueueLifecycle { $0.scene = nil; $0.session?.finish() }
        } else {
            backend.isStepping = true
            backend.scene = nil
            backend.session?.finish()
            backend.isStepping = false
        }
    }
}

@objc(MadoUIKitApplicationDelegate)
@MainActor
final class MadoUIKitApplicationDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = MadoUIKitSceneDelegate.self
        return config
    }
    func applicationWillTerminate(_ application: UIApplication) { UIKitEventLoop.terminate() }
}

@objc(MadoUIKitSceneDelegate)
@MainActor
final class MadoUIKitSceneDelegate: UIResponder, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        UIKitEventLoop.connected(scene)
    }
    func sceneDidDisconnect(_ scene: UIScene) { UIKitEventLoop.disconnected(scene) }
    func sceneDidBecomeActive(_ scene: UIScene) { UIKitEventLoop.activity(scene, active: true) }
    func sceneWillResignActive(_ scene: UIScene) { UIKitEventLoop.activity(scene, active: false) }
    func sceneDidEnterBackground(_ scene: UIScene) { UIKitEventLoop.occluded(scene, hidden: true) }
    func sceneWillEnterForeground(_ scene: UIScene) { UIKitEventLoop.occluded(scene, hidden: false) }
}

#if os(iOS)
/// Optional UIKit recognizers. Raw touch delivery remains enabled.
public struct UIKitGestures: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let pinch = Self(rawValue: 1 << 0)
    public static let rotation = Self(rawValue: 1 << 1)
    public static let pan = Self(rawValue: 1 << 2)
    public static let doubleTap = Self(rawValue: 1 << 3)
}

@MainActor
extension Window {
    /// Enables gesture recognition on a live iOS surface. Pan uses two fingers.
    public func setUIKitGestures(_ gestures: UIKitGestures) throws {
        guard let backend = native as? UIKitWindow else { throw MadoError.unsupportedPlatform }
        try backend.setGestures(gestures)
    }
}

struct UIKitGestureDelta {
    private var start: CGPoint?
    private var last = CGPoint.zero

    mutating func cancelled() -> (TouchPhase, CGPoint)? {
        guard let start else { return nil }
        self.start = nil
        return (.cancelled, CGPoint(x: start.x - last.x, y: start.y - last.y))
    }

    mutating func update(_ value: CGPoint, state: UIGestureRecognizer.State) -> (TouchPhase, CGPoint)? {
        switch state {
        case .began:
            start = value
            last = value
            return (.started, .zero)
        case .changed, .ended:
            guard start != nil else { return nil }
            let delta = CGPoint(x: value.x - last.x, y: value.y - last.y)
            last = value
            if state == .ended { start = nil }
            return (state == .ended ? .ended : .moved, delta)
        case .cancelled, .failed: return cancelled()
        default: return nil
        }
    }
}
#endif

@MainActor
private final class UIKitWindow: NativeWindow {
    #if os(iOS)
    func setGestures(_ gestures: UIKitGestures) throws {
        guard let view else { throw MadoError.eventLoopInactive }
        view.setGestures(gestures)
    }
    #endif
    private var uiWindow: UIWindow?
    private var view: MadoUIKitView?
    private var sceneActive = false
    private var sceneOccluded = false
    private var focused: Bool?
    private var occluded: Bool?
    private let events: (WindowEvent) -> Void
    private let wake: () -> Void
    init(scene: UIWindowScene, attributes: WindowAttributes, events: @escaping (WindowEvent) -> Void, wake: @escaping () -> Void) {
        self.events = events
        self.wake = wake
        let window = MadoUIKitWindow(windowScene: scene)
        let controller = UIViewController()
        let content = MadoUIKitView(frame: scene.coordinateSpace.bounds)
        controller.view = content
        window.rootViewController = controller
        uiWindow = window
        view = content
        content.emitEvent = { [weak self] event in self?.emit(event) }
        #if os(iOS)
        content.contentScaleFactor = scene.screen.scale
        #else
        scene.title = attributes.title
        #endif
        window.keyStatusChanged = { [weak self] in self?.refreshWindowState() }
        window.keyPresses = { [weak self, weak content] presses in
            guard let self, self.uiWindow?.isKeyWindow == true, self.isVisible else { return false }
            return content?.sendKeys(presses) ?? false
        }
        window.suppressSoftDelete = { [weak content] suppressed in content?.suppressSoftDelete = suppressed }
        if attributes.isVisible { window.makeKeyAndVisible() }
        content.setNeedsLayout()
    }
    func emit(_ event: WindowEvent) { guard uiWindow != nil else { return }; events(event); wake() }
    var nativeHandle: NativeWindowHandle? { view.map { .uiKit(Unmanaged.passUnretained($0).toOpaque()) } }
    var scaleFactor: Double { Double(view?.contentScaleFactor ?? 1) }
    var surfaceSize: PhysicalSize { LogicalSize(width: Double(view?.bounds.width ?? 0), height: Double(view?.bounds.height ?? 0)).physical(at: scaleFactor) }
    var outerPosition: PhysicalPosition { .init(x: 0, y: 0) }
    var isVisible: Bool { uiWindow.map { !$0.isHidden } ?? false }
    var isMaximized: Bool { false }
    var isMinimized: Bool { false }
    var isFullscreen: Bool {
        #if os(visionOS)
        false
        #else
        uiWindow != nil
        #endif
    }
    var currentMonitor: Monitor? {
        #if os(visionOS)
        return nil
        #else
        guard let screen = uiWindow?.windowScene?.screen else { return nil }
        return Monitor(name: "Screen", position: .init(x: 0, y: 0), size: LogicalSize(width: screen.bounds.width, height: screen.bounds.height).physical(at: Double(screen.scale)), scaleFactor: Double(screen.scale), refreshRateMillihertz: UInt32(screen.maximumFramesPerSecond * 1000), isPrimary: screen == UIScreen.main)
        #endif
    }
    func setTitle(_ title: String) {
        #if os(visionOS)
        uiWindow?.windowScene?.title = title
        #endif
    }
    func setVisible(_ visible: Bool) {
        guard let window = uiWindow else { return }
        if visible { window.makeKeyAndVisible() } else { window.isHidden = true }
        refreshWindowState()
    }
    func updateScene(active: Bool, occluded: Bool) {
        sceneActive = active
        sceneOccluded = occluded
        refreshWindowState()
    }
    private func refreshWindowState() {
        guard let window = uiWindow else { return }
        let isFocused = sceneActive && window.isKeyWindow && !window.isHidden
        if focused != isFocused {
            focused = isFocused
            if !isFocused {
                view?.releaseKeys()
                #if os(iOS)
                view?.cancelUIKitComposition()
                #endif
            }
            emit(.focused(isFocused))
        }
        let isOccluded = sceneOccluded || window.isHidden
        if occluded != isOccluded {
            occluded = isOccluded
            emit(.occluded(isOccluded))
        }
    }
    func setResizable(_ resizable: Bool) {}
    func setDecorations(_ decorated: Bool) {}
    func setMaximized(_ maximized: Bool) {}
    func setMinimized(_ minimized: Bool) {}
    func setFullscreen(_ fullscreen: Bool) {}
    func setCursor(_ icon: CursorIcon?) {}
    func setOuterPosition(_ position: PhysicalPosition) {}
    func requestSurfaceSize(_ size: SurfaceSize) {}
    func requestRedraw() { emit(.redrawRequested) }
    func requestClose() { emit(.closeRequested) }
    func setIMEEnabled(_ enabled: Bool) throws {
        guard let view else { throw MadoError.eventLoopInactive }
        guard enabled != view.isFirstResponder else { return }
        let changed = enabled ? view.becomeFirstResponder() : view.resignFirstResponder()
        guard changed else { throw MadoError.operationUnavailable("Changing UIKit text input responder") }
        #if os(iOS)
        if !enabled { view.cancelUIKitComposition() }
        #endif
        emit(.ime(enabled ? .enabled : .disabled))
    }
    #if os(iOS)
    func setIMESurroundingText(_ context: IMESurroundingText) throws {
        guard let view else { throw MadoError.eventLoopInactive }
        view.updateUIKitContext(context)
    }
    func setIMECursorArea(position: PhysicalPosition, size: PhysicalSize) throws {
        guard let view else { throw MadoError.eventLoopInactive }
        let scale = view.contentScaleFactor
        view.imeCaret = CGRect(x: CGFloat(position.x) / scale, y: CGFloat(position.y) / scale,
                               width: CGFloat(size.width) / scale, height: CGFloat(size.height) / scale)
    }
    #endif
    func destroy() {
        guard let window = uiWindow else { return }
        #if os(iOS)
        view?.cancelUIKitComposition()
        #endif
        view?.releaseKeys()
        view?.emitEvent = nil
        uiWindow = nil
        view = nil
        window.isHidden = true
        window.rootViewController = nil
        events(.destroyed)
        wake()
    }
}

@MainActor
private final class MadoUIKitWindow: UIWindow {
    var keyStatusChanged: (() -> Void)?
    var keyPresses: ((Set<UIPress>) -> Bool)?
    var suppressSoftDelete: ((Bool) -> Void)?
    private var isDispatchingHardwareDelete = false

    override func becomeKey() {
        super.becomeKey()
        keyStatusChanged?()
    }
    override func resignKey() {
        super.resignKey()
        keyStatusChanged?()
    }
    override func sendEvent(_ event: UIEvent) {
        let oldSuppression = isDispatchingHardwareDelete
        if let presses = event as? UIPressesEvent, keyPresses?(presses.allPresses) == true {
            isDispatchingHardwareDelete = true
            suppressSoftDelete?(true)
        }
        defer {
            isDispatchingHardwareDelete = oldSuppression
            suppressSoftDelete?(oldSuppression)
        }
        // Never consume the event: UIKit still handles shortcuts and text composition.
        super.sendEvent(event)
    }
}

@MainActor
final class MadoUIKitView: UIView, UIKeyInput, UIGestureRecognizerDelegate {
    var emitEvent: ((WindowEvent) -> Void)?
    private var lastSize: PhysicalSize?
    private var lastScale: Double?
    private var pressedKeys: [UInt32: UIKey] = [:]
    private var modifiers: Modifiers = []
    var suppressSoftDelete = false
    #if os(iOS)
    var imeHasContext = false
    var imeText = ""
    var imeSelection = NSRange(location: 0, length: 0)
    var imeMarkedRange: NSRange?
    var imeBeforeMark: (String, NSRange)?
    var imeCaret = CGRect(x: 0, y: 0, width: 1, height: 20)
    var markedTextStyle: [NSAttributedString.Key: Any]?
    weak var inputDelegate: (any UITextInputDelegate)?
    lazy var tokenizer: any UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)
    private var pencilIDs: [ObjectIdentifier: UInt32] = [:]
    private var nextPencilID: UInt32 = 0
    private var managedGestures: [UInt8: UIGestureRecognizer] = [:]
    private var deltas: [UInt8: UIKitGestureDelta] = [:]

    func setGestures(_ gestures: UIKitGestures) {
        for kind: UIKitGestures in [.pinch, .rotation, .pan, .doubleTap] {
            let key = kind.rawValue
            if gestures.contains(kind), managedGestures[key] == nil {
                let recognizer: UIGestureRecognizer
                switch kind {
                case .pinch: recognizer = UIPinchGestureRecognizer(target: self, action: #selector(handleGesture(_:)))
                case .rotation: recognizer = UIRotationGestureRecognizer(target: self, action: #selector(handleGesture(_:)))
                case .doubleTap:
                    let tap = UITapGestureRecognizer(target: self, action: #selector(handleGesture(_:)))
                    tap.numberOfTapsRequired = 2
                    tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
                    recognizer = tap
                default:
                    let pan = UIPanGestureRecognizer(target: self, action: #selector(handleGesture(_:)))
                    pan.minimumNumberOfTouches = 2
                    pan.maximumNumberOfTouches = 2
                    recognizer = pan
                }
                recognizer.delegate = self
                recognizer.cancelsTouchesInView = false
                recognizer.delaysTouchesEnded = false
                managedGestures[key] = recognizer
                addGestureRecognizer(recognizer)
            } else if !gestures.contains(kind), let recognizer = managedGestures.removeValue(forKey: key) {
                var delta = deltas.removeValue(forKey: key)
                removeGestureRecognizer(recognizer)
                if let result = delta?.cancelled() { publishGesture(kind, result) }
            }
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        managedGestures.values.contains { $0 === gestureRecognizer }
            && managedGestures.values.contains { $0 === other }
    }

    @objc func handleGesture(_ recognizer: UIGestureRecognizer) {
        if recognizer is UITapGestureRecognizer {
            if managedGestures[UIKitGestures.doubleTap.rawValue] === recognizer, recognizer.state == .ended {
                emitEvent?(.doubleTapGesture)
            }
            return
        }
        let kind: UIKitGestures, value: CGPoint
        switch recognizer {
        case let pinch as UIPinchGestureRecognizer:
            kind = .pinch; value = CGPoint(x: pinch.scale, y: 0)
        case let rotation as UIRotationGestureRecognizer:
            kind = .rotation; value = CGPoint(x: -rotation.rotation * 180 / .pi, y: 0)
        case let pan as UIPanGestureRecognizer:
            kind = .pan; value = pan.translation(in: self)
        default: return
        }
        let key = kind.rawValue
        guard managedGestures[key] === recognizer else { return }
        if let result = deltas[key, default: UIKitGestureDelta()].update(value, state: recognizer.state) {
            publishGesture(kind, result)
        }
    }

    private func publishGesture(_ kind: UIKitGestures, _ result: (TouchPhase, CGPoint)) {
        let (phase, delta) = result
        switch kind {
        case .pinch: emitEvent?(.pinchGesture(delta: delta.x, phase: phase))
        case .rotation: emitEvent?(.rotationGesture(delta: delta.x, phase: phase))
        default: emitEvent?(.panGesture(x: delta.x, y: delta.y, phase: phase))
        }
    }
    #endif
    override init(frame: CGRect) { super.init(frame: frame); isMultipleTouchEnabled = true; isOpaque = true; backgroundColor = .systemBackground }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    func insertText(_ text: String) {
        #if os(iOS)
        commitUIKitText(text, replacing: imeMarkedRange ?? imeSelection)
        #else
        emitEvent?(.ime(.commit(text)))
        #endif
    }
    func deleteBackward() {
        #if os(iOS)
        if deleteUIKitText(compositionOnly: suppressSoftDelete) { return }
        #endif
        guard !suppressSoftDelete else { return }
        // UIKeyInput provides no surrounding text or deletion range. Send an edit command
        // instead of guessing the UTF-8 length of the selected text or previous grapheme.
        for state: ElementState in [.pressed, .released] {
            emitEvent?(.keyboardInput(KeyEvent(nativeKeyCode: 0, scanCode: 0, state: state,
                 isRepeat: false, modifiers: [], code: "Backspace", logicalKey: .named("Backspace"), isSynthetic: true)))
        }
    }
    func sendKeys(_ presses: Set<UIPress>) -> Bool {
        var handledDelete = false
        for press in presses {
            guard let key = press.key else { continue }
            guard let code = UInt32(exactly: key.keyCode.rawValue) else { continue }
            switch press.phase {
            case .began:
                #if os(iOS)
                // UIKit must edit the marked text before the application sees Backspace.
                // Returning false here leaves the native text-input event unsuppressed.
                if code == 0x2a, imeMarkedRange != nil, pressedKeys[code] == nil { continue }
                #endif
                let repeatPress = pressedKeys.updateValue(key, forKey: code) != nil
                emitKey(key, state: .pressed, repeatPress: repeatPress, synthetic: false)
                handledDelete = handledDelete || code == 0x2a
            case .ended, .cancelled:
                guard pressedKeys.removeValue(forKey: code) != nil else { continue }
                emitKey(key, state: .released, repeatPress: false, synthetic: press.phase == .cancelled)
            default: break
            }
        }
        return handledDelete
    }

    func releaseKeys() {
        let keys = pressedKeys.sorted { $0.key < $1.key }.map(\.value)
        pressedKeys.removeAll()
        updateModifiers([])
        for key in keys { emitKey(key, state: .released, repeatPress: false, synthetic: true, clearModifiers: true) }
    }

    private func updateModifiers(_ next: Modifiers) {
        guard modifiers != next else { return }
        modifiers = next
        emitEvent?(.modifiersChanged(next))
    }

    private func emitKey(_ key: UIKey, state: ElementState, repeatPress: Bool, synthetic: Bool,
                         clearModifiers: Bool = false) {
        guard let raw = UInt32(exactly: key.keyCode.rawValue) else { return }
        var flags: Modifiers = []
        if !clearModifiers {
            if key.modifierFlags.contains(.shift) { flags.insert(.shift) }
            if key.modifierFlags.contains(.control) { flags.insert(.control) }
            if key.modifierFlags.contains(.alternate) { flags.insert(.alt) }
            if key.modifierFlags.contains(.command) { flags.insert(.system) }
        }
        updateModifiers(flags)
        let (code, name, location) = Self.describeHID(raw)
        let typed = Self.printable(key.characters)
        let base = Self.printable(key.charactersIgnoringModifiers)
        let logical = name.map(LogicalKey.named) ?? (typed ?? base).map(LogicalKey.character) ?? .unidentified(raw)
        // UIKeyInput owns committed text when active. Keyboard events still expose the logical key.
        let text = state == .pressed && !isFirstResponder && flags.intersection([.control, .system]).isEmpty ? typed : nil
        let sidedModifiers = pressedKeys.keys.reduce(into: ModifierKeys()) { result, code in
            switch code {
            case 0xe0: result.insert(.leftControl)
            case 0xe1: result.insert(.leftShift)
            case 0xe2: result.insert(.leftAlt)
            case 0xe3: result.insert(.leftSystem)
            case 0xe4: result.insert(.rightControl)
            case 0xe5: result.insert(.rightShift)
            case 0xe6: result.insert(.rightAlt)
            case 0xe7: result.insert(.rightSystem)
            default: break
            }
        }
        emitEvent?(.keyboardInput(KeyEvent(nativeKeyCode: raw, scanCode: raw, state: state,
            isRepeat: repeatPress, modifiers: flags, code: code, location: location, logicalKey: logical,
            keyWithoutModifiers: name.map(LogicalKey.named) ?? base.map(LogicalKey.character),
            text: text, textWithAllModifiers: text, modifierKeys: sidedModifiers, isSynthetic: synthetic)))
    }

    private static func printable(_ text: String) -> String? {
        guard !text.isEmpty, text.unicodeScalars.allSatisfy({
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .privateUse
        }) else { return nil }
        return text
    }

    private static func describeHID(_ raw: UInt32) -> (String?, String?, KeyLocation) {
        switch raw {
        case 0x04...0x1d: return ("Key" + String(UnicodeScalar(UInt8(65 + raw - 4))), nil, .standard)
        case 0x1e...0x27: return ("Digit" + String((raw - 0x1e + 1) % 10), nil, .standard)
        case 0x28: return ("Enter", "Enter", .standard)
        case 0x29: return ("Escape", "Escape", .standard)
        case 0x2a: return ("Backspace", "Backspace", .standard)
        case 0x2b: return ("Tab", "Tab", .standard)
        case 0x2c: return ("Space", nil, .standard)
        case 0x39: return ("CapsLock", "CapsLock", .standard)
        case 0x3a...0x45: let name = "F\(raw - 0x39)"; return (name, name, .standard)
        case 0x4a: return ("Home", "Home", .standard)
        case 0x4b: return ("PageUp", "PageUp", .standard)
        case 0x4c: return ("Delete", "Delete", .standard)
        case 0x4d: return ("End", "End", .standard)
        case 0x4e: return ("PageDown", "PageDown", .standard)
        case 0x4f...0x52:
            let name = ["ArrowRight", "ArrowLeft", "ArrowDown", "ArrowUp"][Int(raw - 0x4f)]
            return (name, name, .standard)
        case 0x58: return ("NumpadEnter", "Enter", .numpad)
        case 0x59...0x62: return ("Numpad" + String((raw - 0x59 + 1) % 10), nil, .numpad)
        case 0xe0...0xe7:
            let name = ["Control", "Shift", "Alt", "Meta"][Int((raw - 0xe0) % 4)]
            let left = raw < 0xe4
            return (name + (left ? "Left" : "Right"), name, left ? .left : .right)
        default: return (nil, nil, .standard)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        #if os(visionOS)
        let scale = Double(contentScaleFactor)
        #else
        let scale = Double(window?.windowScene?.screen.scale ?? contentScaleFactor)
        if contentScaleFactor != scale { contentScaleFactor = scale }
        #endif
        if lastScale != scale { lastScale = scale; emitEvent?(.scaleFactorChanged(scale)) }
        let size = LogicalSize(width: bounds.width, height: bounds.height).physical(at: scale)
        if lastSize != size { lastSize = size; emitEvent?(.surfaceResized(size)) }
    }
    override func draw(_ rect: CGRect) { super.draw(rect); emitEvent?(.redrawRequested) }
    private func sendTouches(_ touches: Set<UITouch>, phase: TouchPhase) {
        for touch in touches {
            let p = touch.location(in: self)
            let scale = contentScaleFactor
            let position = PhysicalPosition(x: Int32(clamping: Int((p.x * scale).rounded())), y: Int32(clamping: Int((p.y * scale).rounded())))
            let pointer = UInt64(UInt(bitPattern: Unmanaged.passUnretained(touch).toOpaque()))
            let pressure: Double? = touch.maximumPossibleForce > 0 ? Double(touch.force / touch.maximumPossibleForce) : nil
            #if os(iOS)
            if touch.type == .pencil {
                let key = ObjectIdentifier(touch)
                if phase == .started, pencilIDs[key] == nil {
                    nextPencilID &+= 1
                    pencilIDs[key] = nextPencilID
                }
                guard let id = pencilIDs[key] else { continue }
                if phase == .ended || phase == .cancelled { pencilIDs.removeValue(forKey: key) }
                let pencil = Self.pencilEvents(id: id, phase: phase, position: position, pressure: pressure,
                                               altitude: touch.altitudeAngle, azimuth: touch.azimuthAngle(in: self))
                for event in pencil { emitEvent?(.pen(event)) }
                continue
            }
            #endif
            emitEvent?(.touch(TouchEvent(id: pointer, phase: phase, position: position, pressure: pressure)))
        }
    }
    #if os(iOS)
    static func pencilEvents(id: UInt32, phase: TouchPhase, position: PhysicalPosition, pressure: Double?,
                             altitude: Double, azimuth: Double) -> [PenEvent] {
        let phases: [PenPhase]
        switch phase {
        case .started: phases = [.entered, .pressed]
        case .moved: phases = [.moved]
        case .ended: phases = [.released, .left]
        case .cancelled: phases = [.canceled, .left]
        }
        func tilt(_ axis: Double) -> Int32? {
            guard altitude.isFinite, azimuth.isFinite, (0 ... .pi / 2).contains(altitude) else { return nil }
            if abs(axis) < 1e-12 { return 0 }
            return Int32((atan2(cos(altitude) * axis, sin(altitude)) * 180 / .pi).rounded())
        }
        let force = pressure.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
        return phases.map { PenEvent(id: id, phase: $0, position: position, pressure: force,
                                     tiltX: tilt(cos(azimuth)), tiltY: tilt(sin(azimuth)),
                                     rotation: nil, barrelButton: false, eraser: false) }
    }
    #endif
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { sendTouches(touches, phase: .started) }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { sendTouches(touches, phase: .moved) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { sendTouches(touches, phase: .ended) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { sendTouches(touches, phase: .cancelled) }
}
#endif
