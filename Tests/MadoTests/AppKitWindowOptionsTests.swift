#if os(macOS)
import AppKit
import Testing
@testable import Mado

extension AppKitTests {
@Suite @MainActor
struct AppKitWindowOptionsTests {
    @Test func auxiliaryWindowDoesNotStartANativeFullscreenTransition() {
        _ = NSApplication.shared
        let backend = AppKitWindow(WindowAttributes(isVisible: false)) { _ in }
        defer { backend.destroy() }
        backend.window.collectionBehavior.insert(.fullScreenAuxiliary)
        backend.setFullscreen(true)
        #expect(!backend.exclusiveFullscreen.spaces.isTransitioning)
        #expect(!backend.isFullscreen)
    }

    @Test func appKitWindowStateIsReadableMutableAndInvalidAfterDestroy() throws {
        _ = NSApplication.shared
        let backend = AppKitWindow(WindowAttributes(isVisible: false)) { _ in }
        let window = Window(id: WindowID(), native: backend)
        defer { window.destroy() }
        try window.setAppKitHasShadow(false)
        #expect(try !window.appKitHasShadow())
        try window.setAppKitHasShadow(true)
        #expect(try window.appKitHasShadow())
        try window.setAppKitDocumentEdited(true)
        #expect(try window.isAppKitDocumentEdited())
        try window.setAppKitTabbingIdentifier("mado-state-test")
        #expect(try window.appKitTabbingIdentifier() == "mado-state-test")
        window.destroy()
        #expect(throws: MadoError.self) { try window.appKitHasShadow() }
        #expect(throws: MadoError.self) { try window.isAppKitDocumentEdited() }
        #expect(throws: MadoError.self) { try window.appKitTabbingIdentifier() }
    }

    @Test func geometryAppearanceAndLevelReflectTheNativeWindow() throws {
        _ = NSApplication.shared
        var events: [WindowEvent] = []
        let backend = AppKitWindow(WindowAttributes(isVisible: false)) { events.append($0) }
        let window = Window(id: WindowID(), native: backend)
        defer { window.destroy() }
        let outerSize = try window.appKitOuterSize()
        #expect(outerSize.width >= window.surfaceSize.width)
        #expect(outerSize.height > window.surfaceSize.height)
        #expect(try window.appKitSurfacePosition().y > 0)
        let insets = try window.appKitSafeArea()
        #expect(insets.top <= window.surfaceSize.height)
        try window.setAppKitTheme(.light)
        try window.setAppKitTheme(.dark)
        #expect(try window.appKitTheme() == .dark)
        #expect(events.contains(.themeChanged(.dark)))
        try window.setAppKitTheme(nil)
        #expect(backend.window.appearance == nil)
        try window.setAppKitWindowLevel(.alwaysOnTop)
        #expect(backend.window.level == .floating)
        try window.setAppKitWindowLevel(.alwaysOnBottom)
        #expect(backend.window.level.rawValue < NSWindow.Level.normal.rawValue)
        try window.setAppKitWindowLevel(.normal)
        #expect(backend.window.level == .normal)
    }

    @Test func resizeGridAppliesOnlyDuringNativeLiveResize() throws {
        _ = NSApplication.shared
        let backend = AppKitWindow(WindowAttributes(isVisible: false)) { _ in }
        let window = Window(id: WindowID(), native: backend)
        defer { window.destroy() }
        let defaultGrid = backend.window.contentResizeIncrements
        try window.setAppKitSurfaceResizeIncrements(.logical(.init(width: 10, height: 8)))
        #expect(try window.appKitSurfaceResizeIncrements() == LogicalSize(width: 10, height: 8).physical(at: window.scaleFactor))
        #expect(backend.window.contentResizeIncrements == defaultGrid)
        backend.windowWillStartLiveResize(Notification(name: NSWindow.willStartLiveResizeNotification, object: backend.window))
        #expect(backend.window.contentResizeIncrements == NSSize(width: 10, height: 8))
        backend.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification, object: backend.window))
        #expect(backend.window.contentResizeIncrements == NSSize(width: 1, height: 1))
        try window.setAppKitSurfaceResizeIncrements(nil)
        #expect(try window.appKitSurfaceResizeIncrements() == nil)
        try window.focusAppKitWindow()
        #expect(try !window.appKitHasFocus())
    }

    @Test func nativeButtonChangesPreserveResizabilityAndTransparencyIsReversible() throws {
        _ = NSApplication.shared
        let backend = AppKitWindow(WindowAttributes(isVisible: false)) { _ in }
        let window = Window(id: WindowID(), native: backend)
        defer { window.destroy() }
        try window.setAppKitEnabledButtons([.minimize])
        #expect(try window.appKitEnabledButtons() == [.minimize])
        #expect(backend.window.styleMask.contains(.resizable))
        try window.setAppKitEnabledButtons(.all)
        #expect(try window.appKitEnabledButtons() == .all)
        try window.setAppKitTransparent(true)
        #expect(!backend.window.isOpaque)
        #expect(backend.window.backgroundColor == .clear)
        try window.setAppKitTransparent(false)
        #expect(backend.window.isOpaque)
        #expect(backend.window.backgroundColor == .windowBackgroundColor)
    }

    @Test func fullscreenParticipationAndUnifiedToolbarPreserveUnrelatedState() throws {
        _ = NSApplication.shared
        let backend = AppKitWindow(WindowAttributes(isVisible: false)) { _ in }
        let window = Window(id: WindowID(), native: backend)
        defer { window.destroy() }
        backend.window.collectionBehavior = [.managed, .fullScreenPrimary]
        try window.setAppKitFullscreenAuxiliary(true)
        #expect(try window.isAppKitFullscreenAuxiliary())
        #expect(backend.window.collectionBehavior.contains(.managed))
        #expect(!backend.window.collectionBehavior.contains(.fullScreenPrimary))
        try window.setAppKitFullscreenAuxiliary(false)
        #expect(try !window.isAppKitFullscreenAuxiliary())
        try window.setAppKitUnifiedTitlebar(true)
        #expect(try window.hasAppKitUnifiedTitlebar())
        try window.setAppKitUnifiedTitlebar(false)
        #expect(backend.window.toolbar == nil)
        let clientToolbar = NSToolbar(identifier: "Mado.Test.ClientToolbar")
        backend.window.toolbar = clientToolbar
        try window.setAppKitUnifiedTitlebar(true)
        try window.setAppKitUnifiedTitlebar(false)
        #expect(backend.window.toolbar === clientToolbar)
        #expect(try !window.hasAppKitUnifiedTitlebar())
    }

    @Test func blurUpdatesInPlaceAndDoesNotReplaceTheRenderingSurface() throws {
        _ = NSApplication.shared
        let backend = AppKitWindow(WindowAttributes(isVisible: false)) { _ in }
        let window = Window(id: WindowID(), native: backend)
        defer { window.destroy() }
        try window.setAppKitBlurMaterial(.sidebar)
        try window.setAppKitBlur(true)
        let blur = try #require(backend.blurView)
        #expect(blur.material == .sidebar)
        try window.setAppKitBlur(true)
        #expect(backend.blurView === blur)
        try window.setAppKitBlurMaterial(.hudWindow)
        #expect(blur.material == .hudWindow)
        #expect(blur.hitTest(.zero) == nil)
        try window.setAppKitBlur(false)
        #expect(blur.superview == nil)
        #expect(backend.window.contentView === backend.view)
        try window.setAppKitContentProtected(true)
        #expect(backend.window.sharingType == .none)
        try window.setAppKitContentProtected(false)
        #expect(backend.window.sharingType == .readOnly)
    }

    @Test func initializationCreatesANonactivatingPanelWithRequestedBehavior() {
        _ = NSApplication.shared
        var attributes = WindowAttributes(isVisible: false, hasDecorations: false)
        attributes.appKit.isNonactivatingPanel = true
        attributes.appKit.fullscreenAuxiliary = true
        attributes.appKit.movableByWindowBackground = true
        let backend = AppKitWindow(attributes) { _ in }
        defer { backend.destroy() }
        #expect(backend.window is NSPanel)
        #expect(backend.window.styleMask.contains(.nonactivatingPanel))
        #expect(backend.window.canBecomeKey)
        #expect(backend.window.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(backend.window.isMovableByWindowBackground)
    }

    @Test func cursorVisibilityIsIndependentOfCursorShape() throws {
        let backend = AppKitWindow(WindowAttributes(isVisible: false)) { _ in }
        let window = Window(id: WindowID(), native: backend)
        defer { window.destroy() }
        try window.setAppKitCursorVisible(false)
        backend.setCursor(.text)
        #expect(!backend.view.cursorVisible)
        try window.setAppKitCursorVisible(true)
        #expect(backend.view.cursorVisible)
    }

    @Test func hiddenTitlebarAndLegacyOpenGLPreferenceAreAppliedAtCreation() {
        var attributes = WindowAttributes(isVisible: false)
        attributes.appKit.titlebarHidden = true
        attributes.appKit.disallowHiDPI = true
        let backend = AppKitWindow(attributes) { _ in }
        defer { backend.destroy() }
        #expect(!backend.window.styleMask.contains(.titled))
        #expect(backend.window.styleMask.contains(.resizable))
        #expect(!backend.view.wantsBestResolutionOpenGLSurface)
        let scale = backend.scaleFactor
        let nativeScale = backend.window.backingScaleFactor
        #expect(scale.bitPattern == Double(nativeScale).bitPattern)
    }

    @Test func nativeChildUsesParentCoordinatesAndClosesWithParent() {
        _ = NSApplication.shared
        let parent = AppKitWindow(WindowAttributes(isVisible: false)) { _ in }
        let child = AppKitWindow(WindowAttributes(isVisible: false)) { _ in }
        defer { parent.destroy(); child.destroy() }
        let offset = PhysicalPosition(x: 24, y: 30)
        child.attach(to: parent, modal: false, position: offset)
        #expect(child.window.parent === parent.window)
        #expect(child.outerPosition == offset)
        child.setOuterPosition(.init(x: 15, y: 20))
        #expect(child.outerPosition == PhysicalPosition(x: 15, y: 20))
        parent.destroy()
        #expect(!child.alive)
        #expect(child.nativeHandle == nil)
    }

    @Test func positionerFlipsBeforeSlidingAndCanClipAnOversizedSurface() {
        let clip = CGRect(x: 0, y: 0, width: 100, height: 100)
        var positioner = AppKitPositioner(anchorRect: CGRect(x: 80, y: 20, width: 10, height: 10))
        positioner.anchorX = .end
        positioner.gravityX = .end
        positioner.adjustX = [.flip, .slide]
        #expect(positioner.place(size: CGSize(width: 30, height: 20), clip: clip).minX == 50)
        positioner.adjustX = [.slide, .resize]
        let clipped = positioner.place(size: CGSize(width: 120, height: 20), clip: clip)
        #expect(clipped.minX == 0)
        #expect(clipped.width == 100)
    }

    @Test func nativeTextClientPublishesUnicodePreeditAndCommit() {
        var events: [WindowEvent] = []
        let backend = AppKitWindow(WindowAttributes(isVisible: false)) { events.append($0) }
        defer { backend.destroy() }
        let view = backend.view
        view.setIMEEnabled(true)
        view.setMarkedText("🍎a", selectedRange: NSRange(location: 2, length: 1),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(view.hasMarkedText())
        #expect(view.markedRange() == NSRange(location: 0, length: 3))
        view.insertText("漢字", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!view.hasMarkedText())
        view.setIMEEnabled(false)
        #expect(events.filter { if case .ime = $0 { return true }; return false } == [
            .ime(.enabled), .ime(.preedit("🍎a", cursor: 4..<5)), .ime(.commit("漢字")), .ime(.disabled),
        ])
    }

    @Test func initialChromeAndLiveLimits() throws {
        _ = NSApplication.shared
        var attributes = WindowAttributes(isVisible: false)
        attributes.appKit.titleVisible = false
        attributes.appKit.hasShadow = false
        attributes.appKit.tabbingIdentifier = "mado-test"
        let backend = AppKitWindow(attributes) { _ in }
        let window = Window(id: WindowID(), native: backend)
        defer { window.destroy() }
        #expect(backend.window.titleVisibility == .hidden)
        #expect(!backend.window.hasShadow)
        #expect(backend.window.tabbingIdentifier == "mado-test")
        let minimum = SurfaceSize.logical(.init(width: 300, height: 100))
        let maximum = SurfaceSize.logical(.init(width: 500, height: 250))
        try window.setAppKitSizeLimits(minimum: minimum, maximum: maximum)
        #expect(backend.window.contentMaxSize == NSSize(width: 500, height: 250))
        #expect(throws: MadoError.self) { try window.setAppKitSizeLimits(minimum: maximum, maximum: minimum) }
        #expect(backend.window.contentMinSize == NSSize(width: 300, height: 100))
        window.destroy()
        #expect(throws: MadoError.self) { try window.setAppKitDocumentEdited(true) }
    }
}
}
#endif
