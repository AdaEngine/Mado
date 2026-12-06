#if os(macOS)
import AppKit
import CoreGraphics
import Foundation
import os

/// A mode returned by Window.appKitDisplays(). Its identity is scoped to its display.
public struct AppKitVideoMode: Equatable, Sendable {
    public let size: PhysicalSize
    public let refreshRateMillihertz: UInt32?
    fileprivate let displayID: CGDirectDisplayID
    fileprivate let modeID: Int32
}

/// A snapshot of a connected AppKit display and its selectable modes.
public struct AppKitDisplay: Equatable, Sendable {
    public let monitor: Monitor
    fileprivate let displayID: CGDirectDisplayID

    /// The currently connected native screen, or nil if it has been disconnected.
    @MainActor public var appKitScreen: NSScreen? {
        NSScreen.screens.first { AppKitExclusiveFullscreen.displayID(for: $0) == displayID }
    }
    public let currentMode: AppKitVideoMode?
    public let modes: [AppKitVideoMode]
}

public extension Window {
    /// Whether this window fills its screen without entering a Space or capturing a display.
    var isAppKitSimpleFullscreen: Bool {
        guard let backend = native as? AppKitWindow, backend.alive else { return false }
        return backend.simpleFullscreen.isActive
    }

    /// Returns true only if the mode changed. Exit Spaces or exclusive fullscreen first.
    @discardableResult
    func setAppKitSimpleFullscreen(_ enabled: Bool) -> Bool {
        guard let backend = native as? AppKitWindow, backend.alive else { return false }
        if !enabled { return backend.simpleFullscreen.exit(window: backend.window, view: backend.view) }
        guard backend.exclusiveFullscreen.spaces.allowsExclusiveEntry(
            isFullscreen: backend.window.styleMask.contains(.fullScreen)),
            !AppKitExclusiveFullscreen.hasClaimedDisplays else { return false }
        return backend.simpleFullscreen.enter(window: backend.window, view: backend.view,
                                               borderlessGame: backend.borderlessGame)
    }

    /// Enumerates the connected displays without changing their configuration.
    static func appKitDisplays() -> [AppKitDisplay] {
        NSScreen.screens.compactMap { screen in
            guard let display = AppKitExclusiveFullscreen.displayID(for: screen) else { return nil }
            return AppKitDisplay(monitor: AppKitEventLoop.monitor(screen), displayID: display,
                currentMode: CGDisplayCopyDisplayMode(display).map { AppKitExclusiveFullscreen.snapshot($0, display: display) },
                modes: AppKitExclusiveFullscreen.modes(for: display).map { AppKitExclusiveFullscreen.snapshot($0, display: display) })
        }
    }

    /// Captures the selected display and switches its mode. Pass nil to restore the previous mode.
    /// Exit native Spaces fullscreen before requesting exclusive fullscreen.
    func setAppKitExclusiveFullscreen(_ mode: AppKitVideoMode?) throws {
        guard let backend = native as? AppKitWindow, backend.alive else { throw MadoError.eventLoopInactive }
        if let mode {
            guard !AppKitSimpleFullscreen.hasOwner else {
                throw MadoError.operationUnavailable("Exit AppKit simple fullscreen before capturing a display")
            }
            try backend.exclusiveFullscreen.enter(mode, window: backend.window)
        } else {
            try backend.exclusiveFullscreen.exit()
        }
    }
}

@MainActor
final class AppKitSimpleFullscreen {
    // Presentation options belong to NSApplication, not NSWindow.
    private static weak var owner: AppKitSimpleFullscreen?
    static var hasOwner: Bool { owner != nil }

    private struct SavedState {
        let frame: NSRect
        let style: NSWindow.StyleMask
        let behavior: NSWindow.CollectionBehavior
        let movable: Bool
        let insets: NSEdgeInsets
        let presentation: NSApplication.PresentationOptions
    }

    private var saved: SavedState?
    var isActive: Bool { saved != nil }

    func enter(window: NSWindow, view: NSView, borderlessGame: Bool = false) -> Bool {
        guard Self.owner == nil, !window.isMiniaturized,
              let screen = window.screen ?? NSScreen.screens.first else { return false }
        let app = NSApplication.shared
        guard !app.windows.contains(where: { candidate in
            candidate.styleMask.contains(.fullScreen) ||
            (candidate.delegate as? AppKitWindow)?.exclusiveFullscreen.spaces.isTransitioning == true
        }) else { return false }
        saved = SavedState(frame: window.frame, style: window.styleMask, behavior: window.collectionBehavior,
                           movable: window.isMovable, insets: view.additionalSafeAreaInsets,
                           presentation: app.presentationOptions)
        Self.owner = self
        // Use a known-valid pair; unrelated saved options can depend on HideDock
        // and must not be carried over after substituting AutoHideDock.
        app.presentationOptions = borderlessGame ? [.hideDock, .hideMenuBar] : [.autoHideDock, .autoHideMenuBar]
        window.collectionBehavior.subtract([.fullScreenPrimary, .fullScreenAuxiliary])
        window.collectionBehavior.insert(.fullScreenNone)
        window.styleMask.subtract([.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView])
        window.isMovable = false
        fit(window: window, view: view, screen: screen)
        return true
    }

    func fit(window: NSWindow, view: NSView, screen: NSScreen) {
        guard isActive else { return }
        view.additionalSafeAreaInsets = screen.safeAreaInsets
        if window.frame != screen.frame { window.setFrame(screen.frame, display: true) }
    }

    @discardableResult
    func exit(window: NSWindow, view: NSView) -> Bool {
        guard let saved else { return false }
        self.saved = nil
        window.styleMask = saved.style
        window.collectionBehavior = saved.behavior
        window.isMovable = saved.movable
        window.setFrame(saved.frame, display: true)
        view.additionalSafeAreaInsets = saved.insets
        NSApplication.shared.presentationOptions = saved.presentation
        Self.owner = nil
        return true
    }
}

/// A mode switch failed and its rollback also reported an error.
public struct AppKitFullscreenRollbackError: LocalizedError {
    public let modeSwitchError: any Error
    public let cleanupError: any Error

    public var errorDescription: String? {
        "Display mode switch failed: \(modeSwitchError.localizedDescription). Cleanup also failed: \(cleanupError.localizedDescription)"
    }
}

@MainActor
final class AppKitDisplayCapture {
    private let capture: () throws -> Void
    private let apply: () throws -> Void
    private let restore: () throws -> Void
    private let release: () throws -> Void
    private(set) var isCaptured = false
    private var didRestoreMode = false

    init(capture: @escaping () throws -> Void, apply: @escaping () throws -> Void,
         restore: @escaping () throws -> Void, release: @escaping () throws -> Void) {
        self.capture = capture
        self.apply = apply
        self.restore = restore
        self.release = release
    }

    func enter() throws {
        guard !isCaptured else { throw MadoError.operationUnavailable("The display is already captured by this window") }
        try capture()
        isCaptured = true
        didRestoreMode = false
        do { try apply() }
        catch {
            let applyError = error
            do { try exit() }
            catch { throw AppKitFullscreenRollbackError(modeSwitchError: applyError, cleanupError: error) }
            throw applyError
        }
    }

    func exit() throws {
        guard isCaptured else { return }
        let restoration = Result {
            if !didRestoreMode {
                try restore()
                didRestoreMode = true
            }
        }
        // If release fails, retain ownership and retry it without another successful mode change.
        try release()
        isCaptured = false
        try restoration.get()
    }
}

/// Tracks AppKit's asynchronous Spaces animation independently of the style mask.
struct AppKitSpacesFullscreenTransition {
    private var target: Bool?
    private var pending: Bool?

    var isTransitioning: Bool { target != nil }

    /// Returns true only when the caller should issue a new native toggle.
    mutating func request(_ desired: Bool, isFullscreen: Bool) -> Bool {
        if isTransitioning {
            pending = desired
            return false
        }
        guard desired != isFullscreen else { return false }
        target = desired
        return true
    }

    /// Also records system-initiated transitions, e.g. the green window button.
    mutating func willTransition(to desired: Bool) {
        if target != desired { pending = nil }
        target = desired
    }

    /// Returns the last queued request if it differs from the completed state.
    mutating func didFinish(entering: Bool) -> Bool? {
        guard target == entering else { return nil }
        let next = pending
        cancel()
        return next == entering ? nil : next
    }

    mutating func didFail(entering: Bool) {
        if target == entering { cancel() }
    }

    mutating func cancel() {
        target = nil
        pending = nil
    }

    func allowsExclusiveEntry(isFullscreen: Bool) -> Bool {
        !isTransitioning && !isFullscreen
    }
}

@MainActor
final class AppKitExclusiveFullscreen {
    // Quartz captures are process-wide; do not capture one display on behalf of two windows.
    private static var claimedDisplays: Set<CGDirectDisplayID> = []
    static var hasClaimedDisplays: Bool { !claimedDisplays.isEmpty }
    private static let log = Logger(subsystem: "org.adaengine.mado", category: "AppKitFullscreen")
    private var capture: AppKitDisplayCapture?
    private var mode: AppKitVideoMode?
    private var restoreWindow: (() -> Void)?
    var isActive: Bool { restoreWindow != nil }
    var hasCapture: Bool { capture?.isCaptured == true }
    var spaces = AppKitSpacesFullscreenTransition()

    static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    static func modes(for display: CGDirectDisplayID) -> [CGDisplayMode] {
        (CGDisplayCopyAllDisplayModes(display, nil) as? [CGDisplayMode] ?? []).filter { $0.isUsableForDesktopGUI() }
    }

    static func snapshot(_ mode: CGDisplayMode, display: CGDirectDisplayID) -> AppKitVideoMode {
        let hz = mode.refreshRate
        let milli = hz.isFinite && hz > 0 ? UInt32(min((hz * 1_000).rounded(), Double(UInt32.max))) : nil
        return AppKitVideoMode(size: .init(width: UInt32(clamping: mode.pixelWidth), height: UInt32(clamping: mode.pixelHeight)),
                              refreshRateMillihertz: milli, displayID: display, modeID: mode.ioDisplayModeID)
    }

    func enter(_ requested: AppKitVideoMode, window: NSWindow) throws {
        guard spaces.allowsExclusiveEntry(isFullscreen: window.styleMask.contains(.fullScreen)) else {
            throw MadoError.operationUnavailable("Wait for the window to finish exiting native fullscreen before capturing a display")
        }
        guard window.isVisible, !window.isMiniaturized else {
            throw MadoError.operationUnavailable("Exclusive fullscreen requires a visible, non-minimized window")
        }
        if mode == requested, isActive { return }
        let display = requested.displayID
        guard let screen = NSScreen.screens.first(where: { Self.displayID(for: $0) == display }),
              let selected = Self.modes(for: display).first(where: { Self.snapshot($0, display: display) == requested }) else {
            throw MadoError.operationUnavailable("The selected AppKit display mode is no longer available")
        }
        try exit()
        guard !Self.claimedDisplays.contains(display) else {
            throw MadoError.operationUnavailable("The selected display is already captured by another Mado window")
        }
        guard let previous = CGDisplayCopyDisplayMode(display) else { throw MadoError.displayUnavailable }
        let beforeFrame = window.frame, beforeStyle = window.styleMask, beforeLevel = window.level
        let transaction = AppKitDisplayCapture(capture: {
            try Self.check(CGDisplayCapture(display), "CGDisplayCapture")
            Self.claimedDisplays.insert(display)
        }, apply: {
            try Self.check(CGDisplaySetDisplayMode(display, selected, nil), "CGDisplaySetDisplayMode")
        }, restore: {
            if CGDisplayIsOnline(display) != 0 {
                try Self.check(CGDisplaySetDisplayMode(display, previous, nil), "CGDisplaySetDisplayMode (restore)")
            }
        }, release: {
            if CGDisplayIsOnline(display) != 0 {
                try Self.check(CGDisplayRelease(display), "CGDisplayRelease")
            }
            Self.claimedDisplays.remove(display)
        })
        capture = transaction
        do { try transaction.enter() }
        catch {
            if !transaction.isCaptured { capture = nil }
            throw error
        }
        restoreWindow = { [weak window] in
            guard let window else { return }
            window.level = beforeLevel
            window.styleMask = beforeStyle
            window.setFrame(beforeFrame, display: true)
        }
        mode = requested
        let responder = window.firstResponder
        window.styleMask = [.borderless]
        window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) + 1)
        let frame = NSScreen.screens.first(where: { Self.displayID(for: $0) == display })?.frame ?? screen.frame
        window.setFrame(frame, display: true)
        window.makeKeyAndOrderFront(nil)
        if let responder { window.makeFirstResponder(responder) }
    }

    func exit() throws {
        let windowRestoration = restoreWindow
        restoreWindow = nil
        mode = nil
        defer {
            windowRestoration?()
            if capture?.isCaptured == false { capture = nil }
        }
        try capture?.exit()
    }

    func restore() {
        do { try exit() }
        catch {
            Self.log.error("Exclusive fullscreen cleanup failed: \(error.localizedDescription, privacy: .public)")
            // Make one more attempt if Quartz did not release our capture.
            if capture?.isCaptured == true {
                do { try exit() }
                catch { Self.log.error("Cannot release captured display: \(error.localizedDescription, privacy: .public)") }
            }
        }
    }

    private static func check(_ result: CGError, _ operation: String) throws {
        guard result == .success else { throw MadoError.systemCall(operation, code: UInt32(truncatingIfNeeded: result.rawValue)) }
    }
}
#endif
