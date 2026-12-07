#if os(Windows) || os(Linux) || os(macOS)
import Foundation
#endif

/// Determines when the loop should dispatch its next batch of events.
public enum ControlFlow: Equatable, Sendable {
    case poll
    case wait
    case waitUntil(ContinuousClock.Instant)
}

public enum StartCause: Equatable, Sendable {
    case `init`
    case poll
    case waitCancelled(start: ContinuousClock.Instant, requestedResume: ContinuousClock.Instant?)
    case resumeTimeReached(start: ContinuousClock.Instant, requestedResume: ContinuousClock.Instant)
}

public enum ElementState: Equatable, Sendable {
    case pressed
    case released
}

public struct Modifiers: OptionSet, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let shift = Modifiers(rawValue: 1 << 0)
    public static let control = Modifiers(rawValue: 1 << 1)
    public static let alt = Modifiers(rawValue: 1 << 2)
    public static let system = Modifiers(rawValue: 1 << 3)
    public static let capsLock = Modifiers(rawValue: 1 << 4)
}

public enum KeyLocation: Equatable, Sendable { case standard, left, right, numpad }

public enum PhysicalKey: Hashable, Sendable {
    /// A layout-independent UI Events code such as `KeyW` or `NumpadEnter`.
    case code(String)
    case unidentified(UInt32)
}

public enum LogicalKey: Hashable, Sendable {
    case named(String)
    case character(String)
    case dead(String?)
    case unidentified(UInt32)

    var legacyName: String? {
        switch self {
        case .named(let name), .character(let name): return name
        case .dead: return "Dead"
        case .unidentified: return nil
        }
    }
}

public struct ModifierKeys: OptionSet, Sendable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }
    public static let leftShift = Self(rawValue: 1 << 0)
    public static let rightShift = Self(rawValue: 1 << 1)
    public static let leftControl = Self(rawValue: 1 << 2)
    public static let rightControl = Self(rawValue: 1 << 3)
    public static let leftAlt = Self(rawValue: 1 << 4)
    public static let rightAlt = Self(rawValue: 1 << 5)
    public static let leftSystem = Self(rawValue: 1 << 6)
    public static let rightSystem = Self(rawValue: 1 << 7)
}

public struct KeyEvent: Equatable, Sendable {
    /// A Windows virtual-key code or an X11 key symbol.
    public let nativeKeyCode: UInt32
    /// An X11 keycode or a Windows scan code. On Windows bit 8 marks an extended code.
    public let scanCode: UInt32
    public let state: ElementState
    public let isRepeat: Bool
    public let modifiers: Modifiers
    /// Logical key name or character, when supplied by the backend.
    public let key: String?
    /// A UI Events physical code on backends that supply one.
    public let code: String?
    public let location: KeyLocation
    public let physicalKey: PhysicalKey
    public let logicalKey: LogicalKey
    /// The logical value of the key with modifiers and lock keys cleared.
    public let keyWithoutModifiers: LogicalKey?
    /// Text produced on keydown, without Ctrl-only control characters.
    public let text: String?
    /// Text including Ctrl-generated control characters when the backend supplies them.
    public let textWithAllModifiers: String?
    public let modifierKeys: ModifierKeys
    public let isSynthetic: Bool

    init(nativeKeyCode: UInt32, scanCode: UInt32, state: ElementState, isRepeat: Bool,
         modifiers: Modifiers, key: String? = nil, code: String? = nil, location: KeyLocation = .standard,
         physicalKey: PhysicalKey? = nil, logicalKey: LogicalKey? = nil, keyWithoutModifiers: LogicalKey? = nil,
         text: String? = nil, textWithAllModifiers: String? = nil, modifierKeys: ModifierKeys = [], isSynthetic: Bool = false) {
        self.nativeKeyCode = nativeKeyCode
        self.scanCode = scanCode
        self.state = state
        self.isRepeat = isRepeat
        self.modifiers = modifiers
        self.key = key ?? logicalKey?.legacyName
        self.code = code
        self.location = location
        self.physicalKey = physicalKey ?? code.map(PhysicalKey.code) ?? .unidentified(scanCode)
        self.logicalKey = logicalKey ?? key.map { key in
            if key == "Unidentified" { return .unidentified(nativeKeyCode) }
            if key == "Dead" { return .dead(nil) }
            return key.count == 1 ? .character(key) : .named(key)
        } ?? .unidentified(nativeKeyCode)
        self.keyWithoutModifiers = keyWithoutModifiers
        self.text = text
        self.textWithAllModifiers = textWithAllModifiers
        self.modifierKeys = modifierKeys
        self.isSynthetic = isSynthetic
    }
}

public enum TouchPhase: Equatable, Sendable {
    case started, moved, ended, cancelled
}

public struct TouchEvent: Equatable, Sendable {
    public let id: UInt64
    public let phase: TouchPhase
    public let position: PhysicalPosition
    public let pressure: Double?
}

public enum PenPhase: Equatable, Sendable { case entered, moved, pressed, released, left, canceled }

public struct PenEvent: Equatable, Sendable {
    public let id: UInt32
    public let phase: PenPhase
    public let position: PhysicalPosition
    public let pressure: Double?
    public let tiltX: Int32?
    public let tiltY: Int32?
    public let rotation: UInt32?
    public let barrelButton: Bool
    public let eraser: Bool
    #if os(Linux)
    public internal(set) var details: TabletToolDetails? = nil
    #endif
}

public enum MouseButton: Equatable, Hashable, Sendable {
    case left, right, middle, back, forward
    case other(UInt16)
}

public enum MouseScrollDelta: Equatable, Sendable {
    case lines(x: Double, y: Double)
    case pixels(x: Double, y: Double)
}

public enum IMEEvent: Equatable, Sendable {
    case enabled
    /// UTF-8 byte offsets within the composing string, when the platform exposes them.
    case preedit(String, cursor: Range<Int>?)
    /// Final text to insert. A commit clears the preedit.
    case commit(String)
    /// Delete UTF-8 bytes before and after the current selection, excluding the preedit.
    case deleteSurrounding(beforeBytes: Int, afterBytes: Int)
    case disabled
}

public enum WindowTheme: Equatable, Sendable { case light, dark }

public struct DeviceID: Hashable, Sendable {
    let value: UInt
    init(_ value: UInt) { self.value = value }
}

public enum DeviceEventPolicy: Sendable { case never, whenFocused, always }

public enum DeviceEvent: Equatable, Sendable {
    case added, removed
    case mouseMotion(x: Double, y: Double)
    case mouseWheel(MouseScrollDelta)
    case button(MouseButton, ElementState)
    case key(scanCode: UInt32, virtualKey: UInt32, state: ElementState)
}

/// An event routed to a specific window or rendering surface.
public enum WindowEvent: Equatable, Sendable {
    case surfaceResized(PhysicalSize)
    case moved(PhysicalPosition)
    case scaleFactorChanged(Double)
    case focused(Bool)
    case themeChanged(WindowTheme)
    case occluded(Bool)
    case closeRequested
    case destroyed
    case redrawRequested
    case keyboardInput(KeyEvent)
    case modifiersChanged(Modifiers)
    case modifierKeysChanged(ModifierKeys)
    case textInput(String)
    case ime(IMEEvent)
    case pointerEntered(PhysicalPosition)
    case pointerMoved(PhysicalPosition)
    case pointerLeft
    #if os(Windows)
    /// The system ended mouse capture while a button was held.
    case pointerCaptureLost
    #endif
    case pointerLockChanged(Bool)
    /// Movement in physical units while the browser cursor is locked.
    case relativePointerMotion(x: Double, y: Double)
    #if os(WASI)
    /// The host removed the canvas. Its owner can retire presentation before destroying the window.
    case webCanvasDetached
    #endif
    case pointerButton(button: MouseButton, state: ElementState, position: PhysicalPosition)
    case mouseWheel(MouseScrollDelta, position: PhysicalPosition)
    case holdGesture(fingers: UInt32, phase: TouchPhase)
    case panGesture(x: Double, y: Double, phase: TouchPhase)
    case pinchGesture(delta: Double, phase: TouchPhase)
    #if os(iOS)
    case doubleTapGesture
    /// A native selection change, in UTF-8 bytes within the supplied surrounding text.
    case uiKitTextSelectionChanged(Range<Int>)
    /// Replace a UTF-8 byte range in the surrounding text supplied by the application.
    case uiKitTextReplacement(range: Range<Int>, text: String)
    #endif
    /// Counterclockwise degrees since the previous update.
    case rotationGesture(delta: Double, phase: TouchPhase)
    /// Local paths on desktop platforms, paths to cache copies on Android, and file names on the web.
    case filesDropped([String])
    #if os(macOS)
    case appKitDragEntered(AppKitDragUpdate)
    case appKitDragMoved(AppKitDragUpdate)
    case appKitDragLeft(UUID)
    case appKitDragDropped(AppKitDrop)
    case appKitOutgoingDragFinished(UUID, AppKitDragAction?)
    #endif
    #if os(Windows)
    case windowsDragEntered(WindowsDragUpdate)
    case windowsDragMoved(WindowsDragUpdate)
    case windowsDragLeft(UUID)
    case windowsDragDropped(WindowsDrop)
    #endif
    #if os(Linux)
    case linuxDragEntered(LinuxDragUpdate)
    case linuxDragMoved(LinuxDragUpdate)
    case linuxDragActionRequested(LinuxDragUpdate)
    case linuxDragLeft(UUID)
    case linuxDragDropped(LinuxDrop)
    case tabletToolButton(id: UInt32, button: TabletToolButton, state: ElementState)
    case tabletToolWheel(id: UInt32, degrees: Double, clicks: Int32)
    case tabletPad(TabletPadEvent)
    #endif
    case touch(TouchEvent)
    case pen(PenEvent)
}

/// Receives event-loop, surface-lifecycle, window, and input callbacks.
@MainActor
public protocol ApplicationHandler {
    func newEvents(_ eventLoop: ActiveEventLoop, cause: StartCause)
    /// Create windows or acquire the available host surface in this callback.
    func canCreateSurfaces(_ eventLoop: ActiveEventLoop)
    /// Release resources tied to a host surface that is becoming unavailable.
    func destroySurfaces(_ eventLoop: ActiveEventLoop)
    func resumed(_ eventLoop: ActiveEventLoop)
    func suspended(_ eventLoop: ActiveEventLoop)
    func windowEvent(_ eventLoop: ActiveEventLoop, windowID: WindowID, event: WindowEvent)
    #if os(macOS)
    /// Choose a physical surface size for AppKit's initial or changed scale. Return nil to keep the suggestion.
    /// This callback runs before the scale and final resize events. Fullscreen geometry is system-controlled.
    func appKitSurfaceSizeForScaleChange(_ eventLoop: ActiveEventLoop, windowID: WindowID,
                                         scaleFactor: Double, suggestedSize: PhysicalSize) -> PhysicalSize?
    #endif
    func deviceEvent(_ eventLoop: ActiveEventLoop, deviceID: DeviceID, event: DeviceEvent)
    func proxyWakeUp(_ eventLoop: ActiveEventLoop)
    func aboutToWait(_ eventLoop: ActiveEventLoop)
    func exiting(_ eventLoop: ActiveEventLoop)
}

public extension ApplicationHandler {
    func newEvents(_ eventLoop: ActiveEventLoop, cause: StartCause) {}
    func destroySurfaces(_ eventLoop: ActiveEventLoop) {}
    func resumed(_ eventLoop: ActiveEventLoop) {}
    func suspended(_ eventLoop: ActiveEventLoop) {}
    #if os(macOS)
    func appKitSurfaceSizeForScaleChange(_ eventLoop: ActiveEventLoop, windowID: WindowID,
                                         scaleFactor: Double, suggestedSize: PhysicalSize) -> PhysicalSize? { nil }
    #endif
    func deviceEvent(_ eventLoop: ActiveEventLoop, deviceID: DeviceID, event: DeviceEvent) {}
    func proxyWakeUp(_ eventLoop: ActiveEventLoop) {}
    func aboutToWait(_ eventLoop: ActiveEventLoop) {}
    func exiting(_ eventLoop: ActiveEventLoop) {}
}
