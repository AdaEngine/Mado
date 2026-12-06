#if os(macOS)
import AppKit
import CoreGraphics
import CoreFoundation
import os

@MainActor
final class AppKitEventLoop: NativeEventLoop {
    private var running = false
    private var launched = false
    private struct WakeState {
        var active = false
        var pending = false
    }
    private let wake = OSAllocatedUnfairLock(initialState: WakeState())
    private var bufferedEvent: NSEvent?
    private var devicePolicy: DeviceEventPolicy = .never
    private var emitDevice: ((DeviceID, DeviceEvent) -> Void)?
    private let app = NSApplication.shared
    private let options: AppKitEventLoopOptions

    init(options: AppKitEventLoopOptions = AppKitEventLoopOptions()) { self.options = options }

    var proxy: EventLoopProxy {
        let wake = self.wake
        return EventLoopProxy { [weak self] in
            let shouldSignal = wake.withLock { state in
                guard state.active, !state.pending else { return false }
                state.pending = true
                return true
            }
            guard shouldSignal else { return }
            // AppKit runs the CF run loop inside nextEvent, but an ordinary main-queue
            // block need not execute while Mado is synchronously driving that loop.
            let runLoop = CFRunLoopGetMain()
            CFRunLoopPerformBlock(runLoop, RunLoop.Mode.common.rawValue as NSString) { [weak self] in
                MainActor.assumeIsolated { self?.postWakeEventIfPending() }
            }
            CFRunLoopWakeUp(runLoop)
        }
    }

    func begin() throws {
        guard !running else { throw MadoError.eventLoopAlreadyRunning }
        if !launched {
            launched = true
            if !app.isRunning {
                let policy: NSApplication.ActivationPolicy = switch options.activationPolicy {
                case .regular: .regular
                case .accessory: .accessory
                case .prohibited: .prohibited
                }
                app.setActivationPolicy(policy)
                if options.createsDefaultMenu { installMenuIfNeeded() }
                app.finishLaunching()
            }
        }
        running = true
        wake.withLock { $0 = WakeState(active: true) }
    }

    func end() {
        running = false
        wake.withLock { $0 = WakeState() }
        bufferedEvent = nil
        devicePolicy = .never
        emitDevice = nil
    }

    func wait(timeout: Duration?) throws {
        guard bufferedEvent == nil, !wake.withLock({ $0.pending }) else { return }
        let seconds = timeout.map { Double($0.components.seconds) + Double($0.components.attoseconds) / 1e18 }
        let deadline = seconds.map { Date(timeIntervalSinceNow: max(0, $0)) } ?? .distantFuture
        bufferedEvent = app.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true)
    }

    func pumpEvents() -> Bool {
        if let bufferedEvent {
            self.bufferedEvent = nil
            dispatch(bufferedEvent)
        }
        // Bound each batch so a busy input queue cannot starve the handler or redraws.
        for _ in 0..<255 {
            guard let event = app.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) else { break }
            dispatch(event)
        }
        app.updateWindows()
        return running
    }

    func takeWakeUp() -> Bool {
        wake.withLock { state in
            defer { state.pending = false }
            return state.pending
        }
    }

    private func postWakeEventIfPending() {
        guard wake.withLock({ $0.pending }) else { return }
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                          timestamp: 0, windowNumber: 0, context: nil,
                                          subtype: Self.wakeSubtype, data1: 0, data2: 0) {
            app.postEvent(event, atStart: false)
        }
    }

    private static let wakeSubtype: Int16 = 0x4D41

    private func dispatch(_ event: NSEvent) {
        if event.type == .applicationDefined && event.subtype.rawValue == Self.wakeSubtype { return }
        if let emitDevice, devicePolicy == .always || (devicePolicy == .whenFocused && app.isActive && app.keyWindow != nil) {
            let id = DeviceID(0) // AppKit does not expose a source device for these events.
            switch event.type {
            case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                if event.deltaX != 0 || event.deltaY != 0 { emitDevice(id, .mouseMotion(x: event.deltaX, y: event.deltaY)) }
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                emitDevice(id, .button(AppKitSurface.button(event), .pressed))
            case .leftMouseUp, .rightMouseUp, .otherMouseUp:
                emitDevice(id, .button(AppKitSurface.button(event), .released))
            case .scrollWheel:
                emitDevice(id, .mouseWheel(AppKitSurface.scroll(event, scale: event.window?.backingScaleFactor ?? 1)))
            default: break
            }
        }
        app.sendEvent(event)
    }

    func listenToDevices(_ policy: DeviceEventPolicy, _ emit: @escaping (DeviceID, DeviceEvent) -> Void) throws {
        // Like winit's AppKit queue hook, this observes events delivered to this process,
        // not global input or an HID device stream.
        devicePolicy = policy
        emitDevice = policy == .never ? nil : emit
    }

    func availableMonitors() -> [Monitor] { NSScreen.screens.map(Self.monitor) }

    static func monitor(_ screen: NSScreen) -> Monitor {
        let main = NSScreen.screens.first
        let scale = screen.backingScaleFactor
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        let refresh: UInt32?
        if #available(macOS 12.0, *), screen.maximumFramesPerSecond > 0 {
            refresh = UInt32(clamping: screen.maximumFramesPerSecond * 1_000)
        } else if let id, let hz = CGDisplayCopyDisplayMode(id)?.refreshRate, hz > 0 {
            refresh = UInt32(clamping: Int((hz * 1_000).rounded()))
        } else { refresh = nil }
        return Monitor(name: screen.localizedName,
                       position: position(x: screen.frame.minX, y: (main?.frame.maxY ?? 0) - screen.frame.maxY),
                       size: LogicalSize(width: screen.frame.width, height: screen.frame.height).physical(at: scale),
                       scaleFactor: scale, refreshRateMillihertz: refresh, isPrimary: screen === main)
    }

    func setClipboardItems(_ items: [AppKitDragItem]) throws {
        let writers = try AppKitDragDestination.pasteboardItems(items)
        let board = NSPasteboard.general
        board.clearContents()
        guard board.writeObjects(writers) else { throw MadoError.operationUnavailable("AppKit clipboard write") }
    }

    func clipboardFormats() -> [String] { NSPasteboard.general.types?.map(\.rawValue) ?? [] }

    func readClipboardItems(formats: [String]) throws -> [AppKitDragItem] {
        guard let items = AppKitDragDestination.snapshot(NSPasteboard.general,
            formats: formats.map { NSPasteboard.PasteboardType($0) }) else { throw MadoError.clipboardTextTooLarge }
        return items
    }

    func setClipboardText(_ text: String) throws {
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString(text, forType: .string) else { throw MadoError.operationUnavailable("AppKit clipboard write") }
    }

    func requestClipboardText(_ reply: @escaping ClipboardReply) {
        let text = NSPasteboard.general.string(forType: .string)
        if let text, text.utf8.count > clipboardByteLimit { reply(.failure(.clipboardTextTooLarge)) }
        else { reply(.success(text)) }
    }

    var allowsAutomaticWindowTabbing: Bool { NSWindow.allowsAutomaticWindowTabbing }
    func setAutomaticWindowTabbing(_ enabled: Bool) { NSWindow.allowsAutomaticWindowTabbing = enabled }
    func hideApplication() { app.hide(nil) }
    func hideOtherApplications() { app.hideOtherApplications(nil) }

    func createWindow(_ attributes: WindowAttributes, events: @escaping (WindowEvent) -> Void) throws -> any NativeWindow {
        guard running else { throw MadoError.eventLoopInactive }
        guard attributes.appKit.positioner?.isValid != false else { throw MadoError.operationUnavailable("Invalid AppKit positioner") }
        guard !NSScreen.screens.isEmpty else { throw MadoError.displayUnavailable }
        let window = AppKitWindow(attributes, emit: events)
        if attributes.isVisible && !attributes.appKit.isNonactivatingPanel && options.activatesIgnoringOtherApps {
            app.activate(ignoringOtherApps: true)
        }
        return window
    }

    func makeChildWindow(_ attributes: WindowAttributes, role: AppKitWindowRole, parent: AppKitWindow,
                         events: @escaping (WindowEvent) -> Void) throws -> AppKitWindow {
        guard running, parent.alive else { throw MadoError.eventLoopInactive }
        guard attributes.appKit.positioner?.isValid != false else { throw MadoError.operationUnavailable("Invalid AppKit positioner") }
        let modal: Bool
        var childAttributes = attributes
        childAttributes.isVisible = false
        childAttributes.isFullscreen = false
        childAttributes.isMaximized = false
        childAttributes.position = nil
        switch role {
        case .popup:
            modal = false
            childAttributes.hasDecorations = false
            childAttributes.appKit.isNonactivatingPanel = !attributes.appKit.popupGrabsKeyboard
            if childAttributes.appKit.positioner == nil, attributes.position == nil {
                childAttributes.appKit.positioner = AppKitPositioner()
            }
        case .dialog(_, let isModal): modal = isModal
        }
        let child = AppKitWindow(childAttributes, emit: events)
        child.attach(to: parent, modal: modal, position: attributes.position)
        if attributes.isVisible { child.setVisible(true) }
        return child
    }

    private func installMenuIfNeeded() {
        guard app.mainMenu == nil else { return }
        let title = ProcessInfo.processInfo.processName
        let menu = NSMenu()
        let item = NSMenuItem()
        menu.addItem(item)
        let submenu = NSMenu(title: title)
        submenu.addItem(withTitle: "Hide \(title)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        submenu.addItem(.separator())
        submenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        item.submenu = submenu
        app.mainMenu = menu
    }

    static func position(x: Double, y: Double, scale: Double = 1) -> PhysicalPosition {
        func convert(_ value: Double) -> Int32 {
            guard value.isFinite else { return 0 }
            return Int32(min(max(value.rounded(), Double(Int32.min)), Double(Int32.max)))
        }
        return PhysicalPosition(x: convert(x * scale), y: convert(y * scale))
    }
}

@MainActor
final class AppKitWindow: NSObject, NativeWindow, NSWindowDelegate {
    let window: NSWindow
    let exclusiveFullscreen = AppKitExclusiveFullscreen()
    let simpleFullscreen = AppKitSimpleFullscreen()
    let view: AppKitSurface
    private let emit: (WindowEvent) -> Void
    private(set) var alive = true
    private weak var appKitParent: AppKitWindow?
    private var appKitChildren: [AppKitWindow] = []
    private var isModalChild = false
    var positioner: AppKitPositioner?
    private var observedScale: Double?
    private var pendingScale: Double?
    private var observedSize: PhysicalSize?
    private var observedPosition: PhysicalPosition?
    private var observedOcclusion: Bool?
    private var observedFocus: Bool?
    var borderlessGame = false
    private var spacesGamePresentation = false
    var blurMaterial: AppKitBlurMaterial = .fullScreenUI
    var blurView: NSVisualEffectView?
    var unifiedTitlebarToolbar: NSToolbar?
    var surfaceResizeIncrements = NSSize(width: 1, height: 1)

    init(_ attributes: WindowAttributes, emit: @escaping (WindowEvent) -> Void) {
        let initialScreen = NSScreen.screens.first { screen in
            guard let point = attributes.position else { return false }
            let rect = CGDisplayBounds((screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0)
            return rect.contains(CGPoint(x: Double(point.x), y: Double(point.y)))
        } ?? NSScreen.screens.first
        let scale = initialScreen?.backingScaleFactor ?? 1
        let size = Self.points(attributes.surfaceSize, scale: scale)
        var mask: NSWindow.StyleMask = [.miniaturizable]
        if attributes.hasDecorations && !attributes.appKit.titlebarHidden { mask.formUnion([.titled, .closable]) }
        if attributes.isResizable { mask.insert(.resizable) }
        let rect = NSRect(origin: .zero, size: size)
        if attributes.appKit.isNonactivatingPanel {
            window = AppKitNativePanel(contentRect: rect, styleMask: mask.union(.nonactivatingPanel),
                                       backing: .buffered, defer: false, screen: initialScreen)
        } else {
            window = AppKitNativeWindow(contentRect: rect, styleMask: mask,
                                        backing: .buffered, defer: false, screen: initialScreen)
        }
        view = AppKitSurface(frame: NSRect(origin: .zero, size: size), emit: emit)
        view.optionAsAlt = attributes.appKit.optionAsAlt
        view.wantsBestResolutionOpenGLSurface = !attributes.appKit.disallowHiDPI
        self.emit = emit
        super.init()
        window.isReleasedWhenClosed = false
        window.title = attributes.title
        window.titleVisibility = attributes.appKit.titleVisible ? .visible : .hidden
        window.titlebarAppearsTransparent = attributes.appKit.titlebarTransparent
        positioner = attributes.appKit.positioner
        borderlessGame = attributes.appKit.borderlessGame
        window.hasShadow = attributes.appKit.hasShadow
        window.isMovableByWindowBackground = attributes.appKit.movableByWindowBackground
        if attributes.appKit.fullscreenAuxiliary { window.collectionBehavior.insert(.fullScreenAuxiliary) }
        if attributes.appKit.fullSizeContentView { window.styleMask.insert(.fullSizeContentView) }
        if let identifier = attributes.appKit.tabbingIdentifier { window.tabbingIdentifier = identifier }
        for button: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = !attributes.appKit.titlebarButtonsVisible
        }
        window.delegate = self
        window.contentView = view
        window.acceptsMouseMovedEvents = true
        if let min = attributes.minSurfaceSize { window.contentMinSize = Self.points(min, scale: scale) }
        if let max = attributes.maxSurfaceSize { window.contentMaxSize = Self.points(max, scale: scale) }
        if let position = attributes.position { setOuterPosition(position) } else { window.center() }
        if attributes.appKit.role == nil { reposition() }
        window.makeFirstResponder(view)
        if attributes.isVisible { setVisible(true) }
        if attributes.isMaximized { setMaximized(true) }
        if attributes.isFullscreen { setFullscreen(true) }
        updateGeometry()
        updateFocus()
        updateOcclusion()
        view.updateTheme()
    }

    var nativeHandle: NativeWindowHandle? { alive ? .appKit(Unmanaged.passUnretained(view).toOpaque()) : nil }
    var surfaceSize: PhysicalSize {
        let rect = view.convertToBacking(view.bounds)
        return LogicalSize(width: rect.width, height: rect.height).physical(at: 1)
    }
    var outerPosition: PhysicalPosition {
        let parentRect = parentContentOnScreen
        return AppKitEventLoop.position(x: window.frame.minX - (parentRect?.minX ?? 0),
                                        y: (parentRect?.maxY ?? desktopTop) - window.frame.maxY)
    }
    var scaleFactor: Double { window.backingScaleFactor }
    var isVisible: Bool { alive && window.isVisible }
    var isMaximized: Bool { alive && window.isZoomed }
    var isMinimized: Bool { alive && window.isMiniaturized }
    var isFullscreen: Bool { alive && (simpleFullscreen.isActive || exclusiveFullscreen.isActive || window.styleMask.contains(.fullScreen)) }
    var currentMonitor: Monitor? { alive ? window.screen.map(AppKitEventLoop.monitor) : nil }
    private var desktopTop: CGFloat { NSScreen.screens.first?.frame.maxY ?? 0 }

    private var parentContentOnScreen: NSRect? {
        guard let parent = appKitParent else { return nil }
        return parent.window.convertToScreen(parent.view.convert(parent.view.bounds, to: nil))
    }

    func attach(to parent: AppKitWindow, modal: Bool, position: PhysicalPosition?) {
        appKitParent = parent
        isModalChild = modal
        parent.appKitChildren.append(self)
        window.styleMask.remove(.miniaturizable)
        if !modal {
            if let position { setOuterPosition(position) }
            else if let area = parentContentOnScreen {
                window.setFrameOrigin(NSPoint(x: area.midX - window.frame.width / 2,
                                              y: area.midY - window.frame.height / 2))
            }
            parent.window.addChildWindow(window, ordered: .above)
            reposition()
        }
        updateGeometry()
    }

    func reposition() {
        guard alive, !isModalChild, !isFullscreen, let positioner, positioner.isValid,
              let screen = appKitParent?.window.screen ?? window.screen ?? NSScreen.screens.first else { return }
        let parentRect = parentContentOnScreen
        let x = parentRect?.minX ?? 0, top = parentRect?.maxY ?? desktopTop
        let work = screen.visibleFrame
        let clip = CGRect(x: work.minX - x, y: top - work.maxY, width: work.width, height: work.height)
        let placement = positioner.place(size: window.frame.size, clip: clip)
        let frame = CGRect(x: x + placement.minX, y: top - placement.minY - max(1, placement.height),
                           width: max(1, placement.width), height: max(1, placement.height))
        if window.frame != frame { window.setFrame(frame, display: window.isVisible) }
    }

    private func detachChildrenAndParent() {
        let children = appKitChildren
        appKitChildren.removeAll()
        for child in children { child.destroy() }
        if let parent = appKitParent {
            if isModalChild, window.sheetParent === parent.window { parent.window.endSheet(window) }
            if window.parent === parent.window { parent.window.removeChildWindow(window) }
            parent.appKitChildren.removeAll { $0 === self }
        }
        appKitParent = nil
    }

    func setTitle(_ title: String) { if alive { window.title = title } }
    func setVisible(_ visible: Bool) {
        guard alive else { return }
        if let parent = appKitParent, isModalChild {
            if visible, window.sheetParent == nil { parent.window.beginSheet(window) }
            if !visible, window.sheetParent === parent.window { parent.window.endSheet(window) }
            updateOcclusion()
            return
        }
        if visible, window.styleMask.contains(.nonactivatingPanel), appKitParent != nil { window.orderFront(nil) }
        else if visible { window.makeKeyAndOrderFront(nil) }
        else {
            simpleFullscreen.exit(window: window, view: view)
            exclusiveFullscreen.restore()
            window.orderOut(nil)
        }
        updateOcclusion()
    }
    func setResizable(_ resizable: Bool) {
        guard alive, !simpleFullscreen.isActive else { return }
        if resizable { window.styleMask.insert(.resizable) } else { window.styleMask.remove(.resizable) }
        window.makeFirstResponder(view)
    }
    func setDecorations(_ decorated: Bool) {
        guard alive, !simpleFullscreen.isActive else { return }
        let mask: NSWindow.StyleMask = [.titled, .closable]
        if decorated { window.styleMask.formUnion(mask) } else { window.styleMask.subtract(mask) }
        window.makeFirstResponder(view)
    }
    func setMaximized(_ maximized: Bool) { if alive, !simpleFullscreen.isActive, window.isZoomed != maximized { window.zoom(nil) } }
    func setMinimized(_ minimized: Bool) {
        guard alive, !simpleFullscreen.isActive, window.isMiniaturized != minimized else { return }
        if minimized { exclusiveFullscreen.restore(); window.miniaturize(nil) }
        else { window.deminiaturize(nil) }
    }
    func setFullscreen(_ fullscreen: Bool) {
        guard alive else { return }
        if fullscreen && (AppKitSimpleFullscreen.hasOwner ||
            !window.collectionBehavior.intersection([.fullScreenAuxiliary, .fullScreenNone]).isEmpty) { return }
        guard !simpleFullscreen.isActive else { return }
        let isInSpaces = window.styleMask.contains(.fullScreen)
        if exclusiveFullscreen.spaces.isTransitioning {
            _ = exclusiveFullscreen.spaces.request(fullscreen, isFullscreen: isInSpaces)
            return
        }
        exclusiveFullscreen.restore()
        guard !exclusiveFullscreen.hasCapture else { return }
        if exclusiveFullscreen.spaces.request(fullscreen, isFullscreen: window.styleMask.contains(.fullScreen)) {
            window.toggleFullScreen(nil)
        }
    }
    func setCursor(_ icon: CursorIcon?) { if alive { view.setCursor(icon) } }
    func setIMEEnabled(_ enabled: Bool) throws { try requireLive(); view.setIMEEnabled(enabled) }
    func setIMECursorArea(position: PhysicalPosition, size: PhysicalSize) throws {
        try requireLive()
        let rect = NSRect(x: Double(position.x), y: Double(position.y), width: Double(size.width), height: Double(size.height))
        view.imeRect = view.convertFromBacking(rect)
        view.inputContext?.invalidateCharacterCoordinates()
    }
    func setIMESurroundingText(_ context: IMESurroundingText) throws { try requireLive(); view.surrounding = context }
    func setOuterPosition(_ position: PhysicalPosition) {
        guard alive, !simpleFullscreen.isActive, !isModalChild else { return }
        let parentRect = parentContentOnScreen
        window.setFrameTopLeftPoint(NSPoint(x: (parentRect?.minX ?? 0) + Double(position.x),
                                           y: (parentRect?.maxY ?? desktopTop) - Double(position.y)))
    }
    func requestSurfaceSize(_ size: SurfaceSize) { if alive, !simpleFullscreen.isActive { window.setContentSize(Self.points(size, scale: scaleFactor)) } }
    func requestRedraw() {
        guard alive else { return }
        // Schedule through Mado's queue so hidden/occluded surfaces can also request a frame.
        emit(.redrawRequested)
    }
    func requestClose() { if alive { emit(.closeRequested) } }
    func destroy() {
        guard alive else { return }
        alive = false
        detachChildrenAndParent()
        simpleFullscreen.exit(window: window, view: view)
        exclusiveFullscreen.spaces.cancel()
        exclusiveFullscreen.restore()
        view.stop()
        window.delegate = nil
        window.orderOut(nil)
        window.close()
        emit(.destroyed)
    }
    private func requireLive() throws { if !alive { throw MadoError.eventLoopInactive } }
    private static func points(_ size: SurfaceSize, scale: Double) -> NSSize {
        let value: LogicalSize
        switch size {
        case .logical(let logical): value = logical
        case .physical(let physical): value = physical.logical(at: scale)
        }
        func dimension(_ value: Double) -> Double { value.isFinite ? min(max(1, value), Double(Int32.max)) : 1 }
        return NSSize(width: dimension(value.width), height: dimension(value.height))
    }
    private func updateGeometry() {
        guard alive else { return }
        let scale = scaleFactor, size = surfaceSize, point = outerPosition
        if scale != observedScale {
            observedScale = scale
            pendingScale = scale
            emit(.scaleFactorChanged(scale))
        }
        if pendingScale == nil, size != observedSize { observedSize = size; emit(.surfaceResized(size)) }
        if point != observedPosition { observedPosition = point; emit(.moved(point)) }
    }
    func scaleProposal(for scale: Double) -> PhysicalSize? {
        guard alive, pendingScale == scale else { return nil }
        return surfaceSize
    }

    func finishScaleChange(_ scale: Double, requested: PhysicalSize?) -> PhysicalSize? {
        guard alive, pendingScale == scale else { return nil }
        if let requested, requested.width > 0, requested.height > 0, requested != surfaceSize,
           !isFullscreen, !exclusiveFullscreen.spaces.isTransitioning, !exclusiveFullscreen.hasCapture {
            // AppKit can synchronously call windowDidResize. Keep the pending flag set until
            // resizing is complete so only the actual final drawable size is delivered.
            requestSurfaceSize(.physical(requested))
        }
        guard alive, pendingScale == scale else { return nil }
        pendingScale = nil
        let actualSize = surfaceSize
        guard observedSize != actualSize else { return nil }
        observedSize = actualSize
        return actualSize
    }
    private func updateFocus() {
        guard alive else { return }
        let focused = window.isKeyWindow
        guard focused != observedFocus else { return }
        observedFocus = focused
        if !focused { view.cancelPointerCapture(); view.releaseInput() }
        emit(.focused(focused))
    }
    private func updateOcclusion() {
        guard alive else { return }
        let occluded = !window.isVisible || !window.occlusionState.contains(.visible)
        if occluded != observedOcclusion { observedOcclusion = occluded; emit(.occluded(occluded)) }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { requestClose(); return false }
    func windowWillClose(_ notification: Notification) {
        guard alive else { return }
        alive = false
        detachChildrenAndParent()
        simpleFullscreen.exit(window: window, view: view)
        exclusiveFullscreen.spaces.cancel()
        exclusiveFullscreen.restore()
        view.stop()
        emit(.destroyed)
    }
    func windowWillEnterFullScreen(_ notification: Notification) {
        spacesGamePresentation = borderlessGame
        exclusiveFullscreen.spaces.willTransition(to: true)
    }
    func window(_ window: NSWindow,
                willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = [])
        -> NSApplication.PresentationOptions {
        Self.fullscreenPresentation(proposedOptions, borderlessGame: spacesGamePresentation)
    }
    static func fullscreenPresentation(_ proposed: NSApplication.PresentationOptions, borderlessGame: Bool)
        -> NSApplication.PresentationOptions {
        guard borderlessGame else { return proposed }
        return proposed.subtracting([.autoHideDock, .autoHideMenuBar]).union([.hideDock, .hideMenuBar])
    }
    func windowWillExitFullScreen(_ notification: Notification) { exclusiveFullscreen.spaces.willTransition(to: false) }
    func windowDidEnterFullScreen(_ notification: Notification) { completeSpacesTransition(entering: true) }
    func windowDidExitFullScreen(_ notification: Notification) { completeSpacesTransition(entering: false) }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { exclusiveFullscreen.spaces.didFail(entering: true) }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { exclusiveFullscreen.spaces.didFail(entering: false) }
    private func completeSpacesTransition(entering: Bool) {
        guard alive, let requested = exclusiveFullscreen.spaces.didFinish(entering: entering) else { return }
        setFullscreen(requested)
    }
    func windowDidMove(_ notification: Notification) { updateGeometry(); appKitChildren.forEach { $0.reposition() } }
    func windowWillStartLiveResize(_ notification: Notification) {
        window.contentResizeIncrements = surfaceResizeIncrements
    }
    func windowDidEndLiveResize(_ notification: Notification) {
        window.contentResizeIncrements = NSSize(width: 1, height: 1)
    }
    func windowDidResize(_ notification: Notification) { updateGeometry(); appKitChildren.forEach { $0.reposition() } }
    func windowDidChangeScreen(_ notification: Notification) {
        if let screen = window.screen ?? NSScreen.screens.first {
            simpleFullscreen.fit(window: window, view: view, screen: screen)
        }
        updateGeometry()
    }
    func windowDidChangeBackingProperties(_ notification: Notification) { updateGeometry() }
    func windowDidBecomeKey(_ notification: Notification) { updateFocus() }
    func windowDidResignKey(_ notification: Notification) { updateFocus() }
    func windowDidChangeOcclusionState(_ notification: Notification) { updateOcclusion() }
}

private final class AppKitNativeWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class AppKitNativePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class AppKitSurface: NSView, @preconcurrency NSTextInputClient {
    private(set) var emit: ((WindowEvent) -> Void)?
    let dragDestination = AppKitDragDestination()
    let cursorControl = AppKitCursorControl()
    private var tracking: NSTrackingArea?
    private var theme: WindowTheme?
    private var cursor: CursorIcon? = .arrow
    private(set) var cursorVisible = true
    private var modifiers: Modifiers = []
    private var sides: ModifierKeys = []
    private var pressed: [UInt16: KeyEvent] = [:]
    var optionAsAlt: AppKitOptionAsAlt = .none
    private var imeEnabled = false
    private var marked = ""
    private var markedSelection = NSRange(location: 0, length: 0)
    var imeRect = NSRect(x: 0, y: 0, width: 1, height: 1)
    var surrounding: IMESurroundingText?

    init(frame: NSRect, emit: @escaping (WindowEvent) -> Void) {
        self.emit = emit
        super.init(frame: frame)
        registerForDraggedTypes(AppKitDragDestination.types)
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func draw(_ dirtyRect: NSRect) { emit?(.redrawRequested) }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateTheme() }
    func updateTheme() {
        let value: WindowTheme = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
        if theme != value { theme = value; emit?(.themeChanged(value)) }
    }
    func cancelPointerCapture() {
        cursorControl.releaseGrab()
        cursorControl.clearMouseDown()
        dragDestination.clearMouseEvent()
    }
    func stop() { cancelPointerCapture(); releaseInput(); dragDestination.reset(); emit = nil }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved, .enabledDuringMouseDrag], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    func setCursor(_ icon: CursorIcon?) {
        cursorControl.customCursor = nil
        cursor = icon
        window?.invalidateCursorRects(for: self)
    }
    func setCursorVisible(_ visible: Bool) {
        guard cursorVisible != visible else { return }
        cursorVisible = visible
        window?.invalidateCursorRects(for: self)
    }
    override func resetCursorRects() {
        guard cursorVisible else { addCursorRect(bounds, cursor: Self.transparentCursor); return }
        if let custom = cursorControl.customCursor { addCursorRect(bounds, cursor: custom); return }
        let native: NSCursor
        switch cursor {
        case .arrow, .wait: native = .arrow
        case .text: native = .iBeam
        case .crosshair: native = .crosshair
        case .pointingHand: native = .pointingHand
        case .move: native = .openHand
        case .notAllowed: native = .operationNotAllowed
        case .resizeHorizontal: native = .resizeLeftRight
        case .resizeVertical: native = .resizeUpDown
        case nil: native = Self.transparentCursor
        }
        addCursorRect(bounds, cursor: native)
    }
    private static let transparentCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }, hotSpot: .zero)
    private func position(_ event: NSEvent) -> PhysicalPosition {
        let point = convertToBacking(convert(event.locationInWindow, from: nil))
        return AppKitEventLoop.position(x: point.x, y: point.y)
    }
    static func button(_ event: NSEvent) -> MouseButton {
        switch event.buttonNumber {
        case 0: .left
        case 1: .right
        case 2: .middle
        case 3: .back
        case 4: .forward
        default: .other(UInt16(clamping: event.buttonNumber))
        }
    }
    static func scroll(_ event: NSEvent, scale: CGFloat) -> MouseScrollDelta {
        if event.hasPreciseScrollingDeltas { return .pixels(x: event.scrollingDeltaX * scale, y: event.scrollingDeltaY * scale) }
        return .lines(x: event.scrollingDeltaX, y: event.scrollingDeltaY)
    }
    override func mouseEntered(with event: NSEvent) { emit?(.pointerEntered(position(event))) }
    override func mouseExited(with event: NSEvent) { emit?(.pointerLeft) }
    override func mouseMoved(with event: NSEvent) { emit?(.pointerMoved(position(event))) }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func rightMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func otherMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    private func click(_ event: NSEvent, _ state: ElementState) {
        if state == .pressed {
            dragDestination.recordMouseEvent(event)
            if event.type == .leftMouseDown { cursorControl.noteMouseDown(event) }
        } else {
            dragDestination.clearMouseEvent()
            if event.type == .leftMouseUp { cursorControl.clearMouseDown() }
        }
        updateModifiers(event)
        emit?(.pointerButton(button: Self.button(event), state: state, position: position(event)))
    }
    override func mouseDown(with event: NSEvent) { click(event, .pressed) }
    override func mouseUp(with event: NSEvent) { click(event, .released) }
    override func rightMouseDown(with event: NSEvent) { click(event, .pressed) }
    override func rightMouseUp(with event: NSEvent) { click(event, .released) }
    override func otherMouseDown(with event: NSEvent) { click(event, .pressed) }
    override func otherMouseUp(with event: NSEvent) { click(event, .released) }
    override func scrollWheel(with event: NSEvent) {
        updateModifiers(event)
        emit?(.mouseWheel(Self.scroll(event, scale: window?.backingScaleFactor ?? 1), position: position(event)))
    }
    private static func phase(_ phase: NSEvent.Phase) -> TouchPhase? {
        if phase.contains(.cancelled) { return .cancelled }
        if phase.contains(.ended) { return .ended }
        if phase.contains(.began) { return .started }
        if phase.contains(.changed) { return .moved }
        return nil
    }
    override func magnify(with event: NSEvent) {
        if let phase = Self.phase(event.phase) { emit?(.pinchGesture(delta: event.magnification, phase: phase)) }
    }
    override func rotate(with event: NSEvent) {
        if let phase = Self.phase(event.phase) { emit?(.rotationGesture(delta: Double(event.rotation), phase: phase)) }
    }
    override func wantsPeriodicDraggingUpdates() -> Bool { true }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        dragDestination.entered(sender, in: self, emit: emit)
    }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        dragDestination.updated(sender, in: self, emit: emit)
    }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        dragDestination.exited(sender, emit: emit)
    }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        dragDestination.perform(sender, in: self, emit: emit)
    }

    private func updateModifiers(_ event: NSEvent) {
        let flags = event.modifierFlags
        var value: Modifiers = []
        if flags.contains(.shift) { value.insert(.shift) }
        if flags.contains(.control) { value.insert(.control) }
        if flags.contains(.option) { value.insert(.alt) }
        if flags.contains(.command) { value.insert(.system) }
        if modifiers != value { modifiers = value; emit?(.modifiersChanged(value)) }
        var keys: ModifierKeys = []
        // Device-dependent NX masks distinguish the physical sides on AppKit events.
        for (mask, key, required): (UInt, ModifierKeys, Modifiers) in [
            (0x02, .leftShift, .shift), (0x04, .rightShift, .shift),
            (0x01, .leftControl, .control), (0x2000, .rightControl, .control),
            (0x20, .leftAlt, .alt), (0x40, .rightAlt, .alt),
            (0x08, .leftSystem, .system), (0x10, .rightSystem, .system)
        ] where flags.rawValue & mask != 0 && value.contains(required) { keys.insert(key) }
        if sides != keys { sides = keys; emit?(.modifierKeysChanged(keys)) }
    }
    private static func text(_ text: String?) -> String? {
        guard let text, !text.isEmpty, text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value) }) else { return nil }
        return text
    }
    private static func named(_ code: String?) -> String? {
        guard let code else { return nil }
        if code.hasPrefix("F"), Int(code.dropFirst()) != nil { return code }
        if code.hasPrefix("Arrow") { return code }
        switch code {
        case "Enter", "NumpadEnter": return "Enter"
        case "ShiftLeft", "ShiftRight": return "Shift"
        case "ControlLeft", "ControlRight": return "Control"
        case "AltLeft", "AltRight": return "Alt"
        case "MetaLeft", "MetaRight": return "Meta"
        case "Tab", "Backspace", "Escape", "CapsLock", "Fn", "NumLock", "Insert", "Home", "PageUp", "Delete", "End", "PageDown", "ContextMenu", "AudioVolumeUp", "AudioVolumeDown", "AudioVolumeMute", "Power": return code
        default: return nil
        }
    }
    private func sendKey(_ event: NSEvent, state: ElementState) {
        let native = UInt32(event.keyCode)
        let code = Self.codes[event.keyCode]
        let named = Self.named(code).map(LogicalKey.named)
        let all = event.type == .flagsChanged ? nil : event.characters
        let text = Self.text(all)
        let plain = event.type == .flagsChanged ? nil : Self.text(event.characters(byApplyingModifiers: []))
        let location: KeyLocation
        if code?.hasPrefix("Numpad") == true || code == "NumLock" { location = .numpad }
        else if ["ShiftLeft", "ControlLeft", "AltLeft", "MetaLeft"].contains(code ?? "") { location = .left }
        else if ["ShiftRight", "ControlRight", "AltRight", "MetaRight"].contains(code ?? "") { location = .right }
        else { location = .standard }
        let key = KeyEvent(nativeKeyCode: native, scanCode: native, state: state,
                           isRepeat: event.type == .keyDown && event.isARepeat, modifiers: modifiers, code: code, location: location,
                           logicalKey: named ?? text.map(LogicalKey.character) ?? plain.map(LogicalKey.character) ?? .unidentified(native),
                           keyWithoutModifiers: named ?? plain.map(LogicalKey.character), text: state == .pressed ? text : nil,
                           textWithAllModifiers: state == .pressed ? all : nil, modifierKeys: sides)
        if state == .pressed { pressed[event.keyCode] = key } else { pressed.removeValue(forKey: event.keyCode) }
        emit?(.keyboardInput(key))
    }
    // Match winit's AppKit policy: preserve the Option flags, replacing only the
    // event's character payload, before passing the event to the native text system.
    static func eventForOptionAsAlt(_ event: NSEvent, mode: AppKitOptionAsAlt) -> NSEvent {
        guard event.type == .keyDown || event.type == .keyUp else { return event }
        let flags = event.modifierFlags
        guard flags.intersection([.control, .command]).isEmpty else { return event }
        let shouldRewrite = switch mode {
        case .none: false
        case .onlyLeft: flags.rawValue & 0x20 != 0 // NX_DEVICELALTKEYMASK
        case .onlyRight: flags.rawValue & 0x40 != 0 // NX_DEVICERALTKEYMASK
        case .both: flags.contains(.option)
        }
        guard shouldRewrite, let characters = event.charactersIgnoringModifiers else { return event }
        return NSEvent.keyEvent(with: event.type, location: event.locationInWindow, modifierFlags: flags,
            timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: event.isARepeat, keyCode: event.keyCode) ?? event
    }

    override func keyDown(with event: NSEvent) {
        let event = Self.eventForOptionAsAlt(event, mode: optionAsAlt)
        updateModifiers(event)
        sendKey(event, state: .pressed)
        if imeEnabled { interpretKeyEvents([event]) }
        else if let text = Self.text(event.characters), !modifiers.contains(.system) { emit?(.textInput(text)) }
    }
    override func keyUp(with event: NSEvent) {
        let event = Self.eventForOptionAsAlt(event, mode: optionAsAlt)
        updateModifiers(event)
        sendKey(event, state: .released)
    }
    override func flagsChanged(with event: NSEvent) {
        updateModifiers(event)
        let down: Bool
        switch event.keyCode {
        case 0x36: down = sides.contains(.rightSystem)
        case 0x37: down = sides.contains(.leftSystem)
        case 0x38: down = sides.contains(.leftShift)
        case 0x39: down = event.modifierFlags.contains(.capsLock)
        case 0x3a: down = sides.contains(.leftAlt)
        case 0x3b: down = sides.contains(.leftControl)
        case 0x3c: down = sides.contains(.rightShift)
        case 0x3d: down = sides.contains(.rightAlt)
        case 0x3e: down = sides.contains(.rightControl)
        case 0x3f: down = event.modifierFlags.contains(.function)
        default: return
        }
        if down != (pressed[event.keyCode] != nil) { sendKey(event, state: down ? .pressed : .released) }
    }
    func releaseInput() {
        let keys = pressed.values.sorted { $0.scanCode < $1.scanCode }
        pressed.removeAll()
        if modifiers != [] { modifiers = []; emit?(.modifiersChanged([])) }
        if sides != [] { sides = []; emit?(.modifierKeysChanged([])) }
        for key in keys {
            emit?(.keyboardInput(KeyEvent(nativeKeyCode: key.nativeKeyCode, scanCode: key.scanCode, state: .released,
                                          isRepeat: false, modifiers: [], code: key.code, location: key.location,
                                          logicalKey: key.logicalKey, keyWithoutModifiers: key.keyWithoutModifiers, isSynthetic: true)))
        }
        inputContext?.discardMarkedText()
        unmarkText()
    }

    func setIMEEnabled(_ enabled: Bool) {
        guard imeEnabled != enabled else { return }
        if !enabled { inputContext?.discardMarkedText(); unmarkText() }
        imeEnabled = enabled
        emit?(.ime(enabled ? .enabled : .disabled))
    }
    func hasMarkedText() -> Bool { !marked.isEmpty }
    func markedRange() -> NSRange {
        hasMarkedText() ? NSRange(location: surrounding?.utf16Selection.lowerBound ?? 0, length: marked.utf16.count) : NSRange(location: NSNotFound, length: 0)
    }
    func selectedRange() -> NSRange {
        if hasMarkedText() { return NSRange(location: markedRange().location + markedSelection.location, length: markedSelection.length) }
        guard let selection = surrounding?.utf16Selection else { return NSRange(location: 0, length: 0) }
        return NSRange(location: selection.lowerBound, length: selection.count)
    }
    private static func string(_ value: Any) -> String? { (value as? NSAttributedString)?.string ?? value as? String }
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard imeEnabled, let text = Self.string(string) else { return }
        marked = text
        markedSelection = selectedRange.location <= text.utf16.count && selectedRange.length <= text.utf16.count - selectedRange.location ? selectedRange : NSRange(location: text.utf16.count, length: 0)
        let cursor: Range<Int>?
        if let start = text.imeUTF8Offset(fromUTF16: markedSelection.location),
           let end = text.imeUTF8Offset(fromUTF16: NSMaxRange(markedSelection)) { cursor = start..<end }
        else { cursor = nil }
        emit?(.ime(.preedit(text, cursor: cursor)))
    }
    func unmarkText() {
        guard hasMarkedText() else { return }
        marked = ""
        markedSelection = NSRange(location: 0, length: 0)
        emit?(.ime(.preedit("", cursor: nil)))
    }
    func insertText(_ string: Any, replacementRange: NSRange) {
        guard let text = Self.string(string), !text.isEmpty else { return }
        if imeEnabled {
            let composing = hasMarkedText()
            marked = ""
            markedSelection = NSRange(location: 0, length: 0)
            if !composing, let surrounding, replacementRange.location != NSNotFound,
               replacementRange.location <= surrounding.text.utf16.count,
               replacementRange.length <= surrounding.text.utf16.count - replacementRange.location,
               let start = surrounding.text.imeUTF8Offset(fromUTF16: replacementRange.location),
               let end = surrounding.text.imeUTF8Offset(fromUTF16: NSMaxRange(replacementRange)),
               start <= surrounding.selection.lowerBound, end >= surrounding.selection.upperBound,
               start != surrounding.selection.lowerBound || end != surrounding.selection.upperBound {
                emit?(.ime(.deleteSurrounding(beforeBytes: surrounding.selection.lowerBound - start,
                                                afterBytes: end - surrounding.selection.upperBound)))
            }
            emit?(.ime(.commit(text)))
        } else { emit?(.textInput(text)) }
    }
    override func doCommand(by selector: Selector) {}
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        var value = surrounding?.text ?? ""
        if hasMarkedText() {
            let selection = surrounding?.utf16Selection ?? 0..<0
            value = (value as NSString).replacingCharacters(in: NSRange(location: selection.lowerBound, length: selection.count), with: marked)
        }
        guard let slice = Range(range, in: value) else { return nil }
        actualRange?.pointee = range
        return NSAttributedString(string: String(value[slice]))
    }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = selectedRange()
        guard let window else { return .zero }
        return window.convertToScreen(convert(imeRect, to: nil))
    }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    // Apple virtual key codes; reference: winit-appkit/src/event.rs (Apache-2.0 OR MIT).
    private static let codes: [UInt16: String] = [
        0x00: "KeyA", 0x01: "KeyS", 0x02: "KeyD", 0x03: "KeyF",
        0x04: "KeyH", 0x05: "KeyG", 0x06: "KeyZ", 0x07: "KeyX",
        0x08: "KeyC", 0x09: "KeyV", 0x0a: "IntlBackslash", 0x0b: "KeyB",
        0x0c: "KeyQ", 0x0d: "KeyW", 0x0e: "KeyE", 0x0f: "KeyR",
        0x10: "KeyY", 0x11: "KeyT", 0x12: "Digit1", 0x13: "Digit2",
        0x14: "Digit3", 0x15: "Digit4", 0x16: "Digit6", 0x17: "Digit5",
        0x18: "Equal", 0x19: "Digit9", 0x1a: "Digit7", 0x1b: "Minus",
        0x1c: "Digit8", 0x1d: "Digit0", 0x1e: "BracketRight", 0x1f: "KeyO",
        0x20: "KeyU", 0x21: "BracketLeft", 0x22: "KeyI", 0x23: "KeyP",
        0x24: "Enter", 0x25: "KeyL", 0x26: "KeyJ", 0x27: "Quote",
        0x28: "KeyK", 0x29: "Semicolon", 0x2a: "Backslash", 0x2b: "Comma",
        0x2c: "Slash", 0x2d: "KeyN", 0x2e: "KeyM", 0x2f: "Period",
        0x30: "Tab", 0x31: "Space", 0x32: "Backquote", 0x33: "Backspace",
        0x35: "Escape", 0x36: "MetaRight", 0x37: "MetaLeft", 0x38: "ShiftLeft",
        0x39: "CapsLock", 0x3a: "AltLeft", 0x3b: "ControlLeft", 0x3c: "ShiftRight",
        0x3d: "AltRight", 0x3e: "ControlRight", 0x3f: "Fn", 0x40: "F17",
        0x41: "NumpadDecimal", 0x43: "NumpadMultiply", 0x45: "NumpadAdd", 0x47: "NumLock",
        0x48: "AudioVolumeUp", 0x49: "AudioVolumeDown", 0x4a: "AudioVolumeMute", 0x4b: "NumpadDivide",
        0x4c: "NumpadEnter", 0x4e: "NumpadSubtract", 0x4f: "F18", 0x50: "F19",
        0x51: "NumpadEqual", 0x52: "Numpad0", 0x53: "Numpad1", 0x54: "Numpad2",
        0x55: "Numpad3", 0x56: "Numpad4", 0x57: "Numpad5", 0x58: "Numpad6",
        0x59: "Numpad7", 0x5a: "F20", 0x5b: "Numpad8", 0x5c: "Numpad9",
        0x5d: "IntlYen", 0x5e: "IntlRo", 0x5f: "NumpadComma", 0x60: "F5",
        0x61: "F6", 0x62: "F7", 0x63: "F3", 0x64: "F8",
        0x65: "F9", 0x66: "Lang2", 0x67: "F11", 0x68: "Lang1",
        0x69: "F13", 0x6a: "F16", 0x6b: "F14", 0x6d: "F10",
        0x6e: "ContextMenu", 0x6f: "F12", 0x71: "F15", 0x72: "Insert",
        0x73: "Home", 0x74: "PageUp", 0x75: "Delete", 0x76: "F4",
        0x77: "End", 0x78: "F2", 0x79: "PageDown", 0x7a: "F1",
        0x7b: "ArrowLeft", 0x7c: "ArrowRight", 0x7d: "ArrowDown", 0x7e: "ArrowUp",
        0x7f: "Power",
    ]
}
#endif
