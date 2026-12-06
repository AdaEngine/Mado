#if os(macOS)
import AppKit

public struct AppKitEventLoopOptions: Sendable {
    public enum ActivationPolicy: Sendable { case regular, accessory, prohibited }
    public var activationPolicy: ActivationPolicy = .regular
    public var createsDefaultMenu = true
    public var activatesIgnoringOtherApps = true
    public init() {}
}

/// Selects which Option keys act as Alt without producing Option-modified characters.
public enum AppKitOptionAsAlt: Equatable, Sendable {
    case none, onlyLeft, onlyRight, both
}

/// Native title-bar button capabilities, independent of title-bar visibility.
public struct AppKitWindowButtons: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let close = Self(rawValue: 1 << 0)
    public static let minimize = Self(rawValue: 1 << 1)
    public static let maximize = Self(rawValue: 1 << 2)
    public static let all: Self = [.close, .minimize, .maximize]
}

/// Materials available for an AppKit backdrop behind the rendering surface.
public enum AppKitBlurMaterial: Equatable, Sendable {
    case fullScreenUI, hudWindow, menu, popover, sidebar, selection, titlebar, headerView, toolTip, underWindowBackground

    var native: NSVisualEffectView.Material {
        switch self {
        case .fullScreenUI: .fullScreenUI
        case .hudWindow: .hudWindow
        case .menu: .menu
        case .popover: .popover
        case .sidebar: .sidebar
        case .selection: .selection
        case .titlebar: .titlebar
        case .headerView: .headerView
        case .toolTip: .toolTip
        case .underWindowBackground: .underWindowBackground
        }
    }
}

/// A native child of a live window in the same event-loop session.
public enum AppKitWindowRole: Equatable, Sendable {
    case popup(parent: WindowID)
    case dialog(parent: WindowID, modal: Bool)

    var parent: WindowID {
        switch self {
        case .popup(let parent), .dialog(let parent, _): parent
        }
    }
}

public struct AppKitWindowOptions: Equatable, Sendable {
    public var role: AppKitWindowRole?
    public var positioner: AppKitPositioner?
    public var popupGrabsKeyboard = false
    public var borderlessGame = false
    public var isNonactivatingPanel = false
    public var fullscreenAuxiliary = false
    public var movableByWindowBackground = false
    /// Hides the title bar without changing the configured text or resizability.
    public var titlebarHidden = false
    /// Legacy OpenGL surface preference; does not change the backing scale or Metal drawable size.
    public var disallowHiDPI = false
    public var titleVisible = true
    public var titlebarTransparent = false
    public var titlebarButtonsVisible = true
    public var fullSizeContentView = false
    public var hasShadow = true
    public var tabbingIdentifier: String?
    public var optionAsAlt: AppKitOptionAsAlt = .none
    public init() {}
}

@MainActor
extension Window {
    public func setAppKitSizeLimits(minimum: SurfaceSize?, maximum: SurfaceSize?) throws {
        let owner = try liveAppKitWindow()
        let minimum = try Self.appKitSizeLimit(minimum, scale: owner.scaleFactor) ?? .zero
        let maximum = try Self.appKitSizeLimit(maximum, scale: owner.scaleFactor)
            ?? NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        guard minimum.width <= maximum.width, minimum.height <= maximum.height else {
            throw MadoError.operationUnavailable("The minimum surface size exceeds the maximum")
        }
        owner.window.contentMinSize = .zero
        owner.window.contentMaxSize = maximum
        owner.window.contentMinSize = minimum
    }

    public func setAppKitTabbingIdentifier(_ identifier: String) throws {
        try liveAppKitWindow().window.tabbingIdentifier = identifier
    }

    public func appKitTabCount() throws -> Int {
        try liveAppKitWindow().window.tabGroup?.windows.count ?? 1
    }

    public func selectAppKitTab(at index: Int) throws {
        guard let group = try liveAppKitWindow().window.tabGroup, group.windows.indices.contains(index) else { return }
        group.selectedWindow = group.windows[index]
    }

    /// Returns the current native title-bar tab group identifier.
    public func appKitTabbingIdentifier() throws -> String {
        try liveAppKitWindow().window.tabbingIdentifier
    }

    /// Gets and sets the native window shadow independently of decorations.
    public func appKitHasShadow() throws -> Bool {
        try liveAppKitWindow().window.hasShadow
    }

    public func setAppKitHasShadow(_ hasShadow: Bool) throws {
        try liveAppKitWindow().window.hasShadow = hasShadow
    }

    /// Returns the native document-edited indicator state.
    public func isAppKitDocumentEdited() throws -> Bool {
        try liveAppKitWindow().window.isDocumentEdited
    }

    public func setAppKitDocumentEdited(_ edited: Bool) throws {
        try liveAppKitWindow().window.isDocumentEdited = edited
    }

    public func appKitOptionAsAlt() throws -> AppKitOptionAsAlt {
        try liveAppKitWindow().view.optionAsAlt
    }

    public func setAppKitOptionAsAlt(_ mode: AppKitOptionAsAlt) throws {
        try liveAppKitWindow().view.optionAsAlt = mode
    }

    /// The frame size, including window decorations, in backing pixels.
    public func appKitOuterSize() throws -> PhysicalSize {
        let owner = try liveAppKitWindow()
        let size = owner.window.frame.size
        return LogicalSize(width: size.width, height: size.height).physical(at: owner.scaleFactor)
    }

    /// The rendering surface's top-left offset within the window frame, in backing pixels.
    public func appKitSurfacePosition() throws -> PhysicalPosition {
        let owner = try liveAppKitWindow()
        let frame = owner.window.frame
        let content = owner.window.convertToScreen(owner.view.convert(owner.view.bounds, to: nil))
        return AppKitEventLoop.position(x: content.minX - frame.minX, y: frame.maxY - content.maxY,
                                        scale: owner.scaleFactor)
    }

    /// Insets from the rendering surface to AppKit's safe area, in backing pixels.
    public func appKitSafeArea() throws -> PhysicalInsets {
        let owner = try liveAppKitWindow()
        let insets = owner.view.safeAreaInsets
        let vertical = LogicalSize(width: insets.top, height: insets.bottom).physical(at: owner.scaleFactor)
        let horizontal = LogicalSize(width: insets.left, height: insets.right).physical(at: owner.scaleFactor)
        return PhysicalInsets(top: vertical.width, left: horizontal.width, bottom: vertical.height,
                              right: horizontal.height)
    }

    /// Overrides the native appearance. Pass nil to inherit the system appearance.
    public func setAppKitTheme(_ theme: WindowTheme?) throws {
        let owner = try liveAppKitWindow()
        owner.window.appearance = switch theme {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        case nil: nil
        }
        owner.view.updateTheme()
    }

    public func appKitTheme() throws -> WindowTheme {
        try liveAppKitWindow().view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }

    public func setAppKitWindowLevel(_ level: WindowLevel) throws {
        let owner = try liveAppKitWindow()
        guard !owner.exclusiveFullscreen.hasCapture else {
            throw MadoError.operationUnavailable("Changing the window level during exclusive fullscreen")
        }
        owner.window.level = switch level {
        case .normal: .normal
        case .alwaysOnTop: .floating
        case .alwaysOnBottom: NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
        }
    }

    public func selectNextAppKitTab() throws { try liveAppKitWindow().window.selectNextTab(nil) }
    public func selectPreviousAppKitTab() throws { try liveAppKitWindow().window.selectPreviousTab(nil) }

    /// Controls the grid used by AppKit while the user resizes the content area.
    public func setAppKitSurfaceResizeIncrements(_ increments: SurfaceSize?) throws {
        let owner = try liveAppKitWindow()
        let size = try Self.appKitSizeLimit(increments, scale: owner.scaleFactor) ?? .zero
        owner.surfaceResizeIncrements = NSSize(width: max(1, size.width), height: max(1, size.height))
        if owner.window.inLiveResize { owner.window.contentResizeIncrements = owner.surfaceResizeIncrements }
    }

    public func appKitSurfaceResizeIncrements() throws -> PhysicalSize? {
        let owner = try liveAppKitWindow()
        let size = owner.surfaceResizeIncrements
        guard size.width > 1 || size.height > 1 else { return nil }
        return LogicalSize(width: size.width, height: size.height).physical(at: owner.scaleFactor)
    }

    public func focusAppKitWindow() throws {
        let owner = try liveAppKitWindow()
        guard owner.window.isVisible, !owner.window.isMiniaturized else { return }
        NSApplication.shared.activate(ignoringOtherApps: true)
        owner.window.makeKeyAndOrderFront(nil)
    }

    public func appKitHasFocus() throws -> Bool { try liveAppKitWindow().window.isKeyWindow }

    /// Requests attention from the Dock. Passing nil makes no new request.
    public func requestAppKitUserAttention(_ attention: UserAttention?) throws {
        _ = try liveAppKitWindow()
        guard let attention else { return }
        NSApplication.shared.requestUserAttention(attention == .critical ? .criticalRequest : .informationalRequest)
    }

    public func setAppKitEnabledButtons(_ buttons: AppKitWindowButtons) throws {
        let owner = try liveAppKitWindow()
        guard !owner.isFullscreen, !owner.exclusiveFullscreen.spaces.isTransitioning,
              !owner.exclusiveFullscreen.hasCapture else {
            throw MadoError.operationUnavailable("Changing title-bar buttons during fullscreen")
        }
        var mask = owner.window.styleMask
        if buttons.contains(.close) { mask.insert(.closable) } else { mask.remove(.closable) }
        if buttons.contains(.minimize) { mask.insert(.miniaturizable) } else { mask.remove(.miniaturizable) }
        owner.window.styleMask = mask
        owner.window.makeFirstResponder(owner.view)
        owner.window.standardWindowButton(.zoomButton)?.isEnabled = buttons.contains(.maximize)
    }

    public func appKitEnabledButtons() throws -> AppKitWindowButtons {
        let window = try liveAppKitWindow().window
        var buttons: AppKitWindowButtons = []
        if window.styleMask.contains(.closable) { buttons.insert(.close) }
        if window.styleMask.contains(.miniaturizable) { buttons.insert(.minimize) }
        if window.standardWindowButton(.zoomButton)?.isEnabled == true { buttons.insert(.maximize) }
        return buttons
    }

    /// Allows renderer alpha to show through the native window background.
    public func setAppKitTransparent(_ transparent: Bool) throws {
        let owner = try liveAppKitWindow()
        owner.window.isOpaque = !transparent
        owner.window.backgroundColor = transparent ? .clear : .windowBackgroundColor
    }

    /// Controls whether this window can accompany a primary fullscreen window in its Space.
    public func setAppKitFullscreenAuxiliary(_ enabled: Bool) throws {
        let owner = try liveAppKitWindow()
        guard !owner.isFullscreen, !owner.exclusiveFullscreen.spaces.isTransitioning,
              !owner.exclusiveFullscreen.hasCapture else {
            throw MadoError.operationUnavailable("Changing fullscreen participation during fullscreen")
        }
        if enabled {
            owner.window.collectionBehavior.remove(.fullScreenPrimary)
            owner.window.collectionBehavior.insert(.fullScreenAuxiliary)
        } else {
            owner.window.collectionBehavior.remove(.fullScreenAuxiliary)
        }
    }

    public func isAppKitFullscreenAuxiliary() throws -> Bool {
        try liveAppKitWindow().window.collectionBehavior.contains(.fullScreenAuxiliary)
    }

    /// Applies AppKit's unified toolbar style without replacing a client-owned toolbar.
    public func setAppKitUnifiedTitlebar(_ enabled: Bool) throws {
        let owner = try liveAppKitWindow()
        if enabled {
            if owner.window.toolbar == nil {
                let toolbar = NSToolbar(identifier: "Mado.UnifiedTitlebar")
                owner.unifiedTitlebarToolbar = toolbar
                owner.window.toolbar = toolbar
            }
            owner.window.toolbarStyle = .unified
        } else {
            if let toolbar = owner.unifiedTitlebarToolbar, owner.window.toolbar === toolbar {
                owner.window.toolbar = nil
            }
            owner.unifiedTitlebarToolbar = nil
            owner.window.toolbarStyle = .automatic
        }
    }

    public func hasAppKitUnifiedTitlebar() throws -> Bool {
        let window = try liveAppKitWindow().window
        return window.toolbar != nil && window.toolbarStyle == .unified
    }

    /// Enables a native visual-effect backdrop. Use a transparent window and renderer to reveal it.
    public func setAppKitBlur(_ enabled: Bool) throws {
        let owner = try liveAppKitWindow()
        guard enabled else {
            owner.blurView?.removeFromSuperview()
            owner.blurView = nil
            return
        }
        guard owner.blurView == nil else { return }
        let blur = AppKitBackdropView(frame: owner.view.bounds)
        blur.autoresizingMask = [.width, .height]
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.material = owner.blurMaterial.native
        owner.view.addSubview(blur, positioned: .below, relativeTo: nil)
        owner.blurView = blur
    }

    public func setAppKitBlurMaterial(_ material: AppKitBlurMaterial) throws {
        let owner = try liveAppKitWindow()
        owner.blurMaterial = material
        owner.blurView?.material = material.native
    }

    public func appKitBlurMaterial() throws -> AppKitBlurMaterial { try liveAppKitWindow().blurMaterial }

    /// Requests the legacy AppKit window-sharing policy. This is not a screen capture guarantee.
    public func setAppKitContentProtected(_ protected: Bool) throws {
        try liveAppKitWindow().window.sharingType = protected ? .none : .readOnly
    }

    /// Controls Dock and menu-bar visibility on the next fullscreen entry.
    public func setAppKitBorderlessGame(_ enabled: Bool) throws {
        try liveAppKitWindow().borderlessGame = enabled
    }

    public func isAppKitBorderlessGame() throws -> Bool { try liveAppKitWindow().borderlessGame }

    public func setAppKitPositioner(_ positioner: AppKitPositioner?) throws {
        let owner = try liveAppKitWindow()
        guard positioner?.isValid != false else { throw MadoError.operationUnavailable("Invalid AppKit positioner") }
        owner.positioner = positioner
        owner.reposition()
    }

    public func appKitPositioner() throws -> AppKitPositioner? { try liveAppKitWindow().positioner }

    public func repositionAppKitWindow() throws { try liveAppKitWindow().reposition() }

    private func liveAppKitWindow() throws -> AppKitWindow {
        guard let owner = native as? AppKitWindow, owner.alive else { throw MadoError.eventLoopInactive }
        return owner
    }

    private static func appKitSizeLimit(_ size: SurfaceSize?, scale: Double) throws -> NSSize? {
        guard let size else { return nil }
        let points: LogicalSize = switch size {
        case .logical(let value): value
        case .physical(let value): value.logical(at: scale)
        }
        guard points.width.isFinite, points.height.isFinite, points.width > 0, points.height > 0 else {
            throw MadoError.operationUnavailable("Invalid surface size limit")
        }
        return NSSize(width: points.width, height: points.height)
    }
}

private final class AppKitBackdropView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
#endif
