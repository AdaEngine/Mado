#if os(Linux)
import CWayland

final class WaylandWindow: LinuxWindowControls {
    var linuxDropHandler: LinuxDropHandler?
    let surface: OpaquePointer
    let parentSurface: OpaquePointer?
    let dropFormats: [String]
    let dropAction: LinuxDragAction
    private unowned let owner: WaylandEventLoop
    private let role: OpaquePointer
    private let toplevel: OpaquePointer?
    private let popup: OpaquePointer?
    private let dialog: OpaquePointer?
    private var popupPosition = PhysicalPosition(x: 0, y: 0)
    private var popupToken: UInt32 = 0
    private let events: (WindowEvent) -> Void
    private var logicalSize: LogicalSize
    private var configuredSize: LogicalSize?
    private var enteredOutputs: [OpaquePointer] = []
    private var isConfigured = false
    private var isAlive = true
    private(set) var isResizable: Bool
    private var minimum: SurfaceSize?
    private var maximum: SurfaceSize?
    private var decoration: OpaquePointer?
    private var decorationMode: UInt32?
    private var clientFrame: WaylandFrame?
    private var fractionalScale: OpaquePointer?
    private var viewport: OpaquePointer?
    private var preferredScale: Double?
    private var frameCallback: OpaquePointer?
    private var redrawPending = false
    private var requestedDecoration: Bool
    private let preferClientDecorations: Bool
    private var preferredTheme: WindowTheme?
    private var configuredActive = false
    private var windowCapabilities: Set<UInt32>?
    private var isSuspended = false
    private var lockedPointer: OpaquePointer?
    private var confinedPointer: OpaquePointer?
    private var activation: WaylandActivation?
    private(set) var title: String
    private let appID: String
    private(set) var scaleFactor: Double = 1
    private(set) var isVisible: Bool
    private(set) var isMaximized = false
    private(set) var isFullscreen = false
    private(set) var cursor: CursorIcon? = .arrow
    private(set) var imeEnabled = false
    private(set) var imeArea: (PhysicalPosition, PhysicalSize)?
    private(set) var imeContext: IMESurroundingText?

    init(owner: WaylandEventLoop, attributes: WindowAttributes, parent: WaylandWindow?,
         events: @escaping (WindowEvent) -> Void) throws {
        self.owner = owner
        self.events = events
        parentSurface = parent?.surface
        title = attributes.title
        dropFormats = attributes.linux.dropFormats.filter { (try? validateLinuxTransferFormat($0)) != nil }
        dropAction = attributes.linux.dropAction
        appID = attributes.linux.applicationID ?? "org.mado.window"
        requestedDecoration = attributes.hasDecorations
        preferClientDecorations = attributes.linux.waylandPreferClientDecorations
        preferredTheme = attributes.linux.theme
        logicalSize = attributes.surfaceSize.physical(at: 1).logical(at: 1)
        isVisible = attributes.isVisible
        isResizable = attributes.isResizable
        minimum = attributes.minSurfaceSize
        maximum = attributes.maxSurfaceSize
        if attributes.linux.waylandRole != nil && parent?.isAlive != true { throw MadoError.eventLoopInactive }
        guard let compositor = owner.compositor, let shell = owner.shell,
              let surface = wl_compositor_create_surface(compositor) else { throw MadoError.displayUnavailable }
        guard let role = xdg_wm_base_get_xdg_surface(shell, surface) else {
            wl_surface_destroy(surface)
            throw MadoError.displayUnavailable
        }
        let nativeRole: (toplevel: OpaquePointer?, popup: OpaquePointer?, dialog: OpaquePointer?)
        do {
            nativeRole = try Self.createRole(attributes.linux.waylandRole, role: role, shell: shell, owner: owner,
                                             parent: parent, size: logicalSize.physical(at: 1))
        } catch {
            xdg_surface_destroy(role)
            wl_surface_destroy(surface)
            throw error
        }
        self.surface = surface
        self.role = role
        toplevel = nativeRole.toplevel
        popup = nativeRole.popup
        dialog = nativeRole.dialog
        let context = Unmanaged.passUnretained(self).toOpaque()
        wl_surface_add_listener(surface, waylandSurfaceListener, context)
        xdg_surface_add_listener(role, xdgSurfaceListener, context)
        if let toplevel {
            xdg_toplevel_add_listener(toplevel, xdgToplevelListener, context)
            xdg_toplevel_set_app_id(toplevel, appID)
        }
        if let popup { xdg_popup_add_listener(popup, xdgPopupListener, context) }
        configureExtensions()
        setTitle(attributes.title)
        applySizeLimits()
        if attributes.isMaximized { setMaximized(true) }
        if attributes.isFullscreen { setFullscreen(true) }
        wl_surface_commit(surface)
        if let token = attributes.linux.activationToken { try? activate(with: token) }
    }

    private static func createRole(_ requested: WaylandWindowRole?, role: OpaquePointer, shell: OpaquePointer,
                                   owner: WaylandEventLoop, parent: WaylandWindow?, size: PhysicalSize)
        throws -> (toplevel: OpaquePointer?, popup: OpaquePointer?, dialog: OpaquePointer?) {
        if case .popup(_, let placement, let grab) = requested {
            guard let parent, parent.isConfigured else {
                throw MadoError.operationUnavailable("Wayland popup parent needs an initial configure")
            }
            let seat = owner.seat
            let serial = seat?.actionSerial(for: parent.surface)
            if grab && serial == nil {
                throw MadoError.operationUnavailable("Wayland popup grab requires a pointer press or touch-down on the parent")
            }
            let positioner = try makePositioner(placement, shell: shell, size: size)
            defer { xdg_positioner_destroy(positioner) }
            guard let popup = xdg_surface_get_popup(role, parent.role, positioner) else { throw MadoError.displayUnavailable }
            if grab, let seat, let serial { xdg_popup_grab(popup, seat.handle, serial) }
            return (nil, popup, nil)
        }
        var dialogManager: OpaquePointer?
        if case .dialog(_, let modal) = requested {
            guard parent?.toplevel != nil else { throw MadoError.operationUnavailable("A Wayland dialog needs a toplevel parent") }
            if modal {
                guard let manager = owner.protocolObject("xdg_wm_dialog_v1") else {
                    throw MadoError.operationUnavailable("Wayland xdg-dialog")
                }
                dialogManager = manager
            }
        }
        guard let toplevel = xdg_surface_get_toplevel(role) else { throw MadoError.displayUnavailable }
        if let parent { xdg_toplevel_set_parent(toplevel, parent.toplevel) }
        var dialog: OpaquePointer?
        if let dialogManager {
            guard let handle = xdg_wm_dialog_v1_get_xdg_dialog(dialogManager, toplevel) else {
                xdg_toplevel_destroy(toplevel)
                throw MadoError.displayUnavailable
            }
            dialog = handle
            xdg_dialog_v1_set_modal(handle)
        }
        return (toplevel, nil, dialog)
    }

    private static func makePositioner(_ options: WaylandPopupPositioner, shell: OpaquePointer,
                                       size: PhysicalSize) throws -> OpaquePointer {
        guard options.anchorSize.width > 0, options.anchorSize.height > 0,
              let positioner = xdg_wm_base_create_positioner(shell) else {
            throw MadoError.operationUnavailable("Wayland popup anchor rectangle")
        }
        xdg_positioner_set_size(positioner, max(1, Int32(clamping: size.width)), max(1, Int32(clamping: size.height)))
        xdg_positioner_set_anchor_rect(positioner, options.anchorPosition.x, options.anchorPosition.y,
                                       Int32(clamping: options.anchorSize.width), Int32(clamping: options.anchorSize.height))
        xdg_positioner_set_anchor(positioner, options.anchor.rawValue)
        xdg_positioner_set_gravity(positioner, options.gravity.rawValue)
        xdg_positioner_set_constraint_adjustment(positioner, options.constraints.rawValue)
        xdg_positioner_set_offset(positioner, options.offset.x, options.offset.y)
        return positioner
    }

    var nativeHandle: NativeWindowHandle? {
        guard isAlive, let display = owner.display else { return nil }
        return .wayland(display: display, surface: surface)
    }
    var surfaceSize: PhysicalSize { isAlive ? logicalSize.physical(at: scaleFactor) : PhysicalSize(width: 0, height: 0) }
    var outerPosition: PhysicalPosition { popupPosition }
    var isMinimized: Bool { false }
    var currentMonitor: Monitor? { isAlive ? enteredOutputs.compactMap { owner.monitor($0) }.max { $0.scaleFactor < $1.scaleFactor } : nil }
    var hasFocus: Bool { isAlive && owner.seat?.keyboardFocus == surface }
    var isDecorated: Bool {
        isAlive && !isFullscreen && (clientFrame?.insets.top ?? 0 > 0
            || decorationMode == UInt32(ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE.rawValue))
    }

    func setTitle(_ title: String) {
        guard isAlive else { return }
        self.title = title
        if let toplevel { xdg_toplevel_set_title(toplevel, title) }
        if isConfigured { updateFrame() }
    }

    func setVisible(_ visible: Bool) {
        guard isAlive && isVisible != visible else { return }
        isVisible = visible
        if !visible {
            if let frameCallback { wl_callback_destroy(frameCallback); self.frameCallback = nil }
            redrawPending = false
            updateFrame()
            wl_surface_attach(surface, nil, 0, 0)
            wl_surface_commit(surface)
            isConfigured = false
        } else { wl_surface_commit(surface) }
    }

    func setResizable(_ resizable: Bool) {
        guard isAlive && isResizable != resizable else { return }
        isResizable = resizable
        updateFrame()
        if isConfigured { setWindowGeometry() }
        applySizeLimits()
        wl_surface_commit(surface)
    }

    func setDecorations(_ decorated: Bool) {
        guard isAlive, requestedDecoration != decorated else { return }
        requestedDecoration = decorated
        updateFrame()
        if isConfigured { setWindowGeometry() }
        updateDecoration()
        wl_surface_commit(surface)
    }
    func setOuterPosition(_ position: PhysicalPosition) {}

    func setIMEEnabled(_ enabled: Bool) throws {
        guard isAlive, owner.hasIME else { throw MadoError.operationUnavailable("Wayland text-input protocol") }
        guard imeEnabled != enabled else { return }
        imeEnabled = enabled
        owner.updateIME(for: self)
        emit(.ime(enabled ? .enabled : .disabled))
    }

    func setIMECursorArea(position: PhysicalPosition, size: PhysicalSize) throws {
        guard isAlive, owner.hasIME else { throw MadoError.operationUnavailable("Wayland text-input protocol") }
        imeArea = (position, size)
        owner.updateIME(for: self)
    }

    func setIMESurroundingText(_ context: IMESurroundingText) throws {
        guard isAlive, owner.hasIME else { throw MadoError.operationUnavailable("Wayland text-input protocol") }
        guard context.selection.count <= waylandIMEContextByteLimit else {
            throw MadoError.operationUnavailable("Wayland IME selection longer than 4000 bytes")
        }
        imeContext = context
        owner.updateIME(for: self)
    }
    func setCursor(_ icon: CursorIcon?) {
        guard isAlive else { return }
        cursor = icon
        owner.updateCursor(for: self)
    }

    func setMaximized(_ maximized: Bool) {
        guard isAlive, let toplevel else { return }
        if maximized { xdg_toplevel_set_maximized(toplevel) } else { xdg_toplevel_unset_maximized(toplevel) }
    }

    func setMinimized(_ minimized: Bool) {
        if isAlive, minimized, let toplevel { xdg_toplevel_set_minimized(toplevel) }
    }

    func setFullscreen(_ fullscreen: Bool) {
        guard isAlive, let toplevel else { return }
        if fullscreen { xdg_toplevel_set_fullscreen(toplevel, nil) } else { xdg_toplevel_unset_fullscreen(toplevel) }
    }

    func setBorderlessFullscreen(on monitor: Monitor?) throws {
        guard isAlive, let toplevel else { throw MadoError.operationUnavailable("Wayland toplevel fullscreen") }
        if let monitor {
            guard let output = owner.output(for: monitor) else { throw MadoError.operationUnavailable("Wayland output") }
            xdg_toplevel_set_fullscreen(toplevel, output)
        } else {
            xdg_toplevel_set_fullscreen(toplevel, nil)
        }
    }

    func requestSurfaceSize(_ size: SurfaceSize) {
        guard isAlive, popup == nil else { return }
        let logical = size.physical(at: scaleFactor).logical(at: scaleFactor)
        guard !isMaximized && !isFullscreen && logicalSize != logical else { return }
        logicalSize = logical
        applySizeLimits()
        if isConfigured {
            setWindowGeometry()
            emit(.surfaceResized(surfaceSize))
            requestRedraw()
        }
    }

    func requestRedraw() {
        guard isAlive && isVisible && isConfigured else { return }
        if frameCallback == nil { emit(.redrawRequested) }
        else { redrawPending = true }
    }
    func requestClose() { if isAlive { emit(.closeRequested) } }

    func destroy() {
        guard isAlive else { return }
        isAlive = false
        owner.destroyChildren(of: surface)
        if let frameCallback { wl_callback_destroy(frameCallback) }
        frameCallback = nil
        activation?.close()
        activation = nil
        clearGrab()
        clientFrame?.destroy()
        clientFrame = nil
        if let decoration { zxdg_toplevel_decoration_v1_destroy(decoration) }
        if let fractionalScale { wp_fractional_scale_v1_destroy(fractionalScale) }
        if let viewport { wp_viewport_destroy(viewport) }
        owner.forgetWindow(surface)
        if let popup { xdg_popup_destroy(popup) }
        if let dialog { xdg_dialog_v1_destroy(dialog) }
        if let toplevel { xdg_toplevel_destroy(toplevel) }
        xdg_surface_destroy(role)
        wl_surface_destroy(surface)
        emit(.destroyed)
    }

    func configureToplevel(width: Int32, height: Int32, states: Set<UInt32>) {
        isMaximized = states.contains(UInt32(XDG_TOPLEVEL_STATE_MAXIMIZED.rawValue))
        isFullscreen = states.contains(UInt32(XDG_TOPLEVEL_STATE_FULLSCREEN.rawValue))
        configuredActive = states.contains(UInt32(XDG_TOPLEVEL_STATE_ACTIVATED.rawValue))
        let suspended = states.contains(UInt32(XDG_TOPLEVEL_STATE_SUSPENDED.rawValue))
        if isSuspended != suspended {
            isSuspended = suspended
            emit(.occluded(suspended))
        }
        prepareFrame()
        let insets = clientFrame?.insets ?? WaylandFrame.Insets()
        if width > 0 && height > 0 {
            configuredSize = LogicalSize(width: Double(max(1, width - insets.x)), height: Double(max(1, height - insets.y)))
        }
    }

    func configurePopup(x: Int32, y: Int32, width: Int32, height: Int32) {
        let position = PhysicalPosition(x: Int32(clamping: Int64((Double(x) * scaleFactor).rounded())),
                                        y: Int32(clamping: Int64((Double(y) * scaleFactor).rounded())))
        if popupPosition != position {
            popupPosition = position
            emit(.moved(position))
        }
        if width > 0 && height > 0 { configuredSize = LogicalSize(width: Double(width), height: Double(height)) }
    }

    func repositionPopup(_ options: WaylandPopupPositioner) throws {
        guard isAlive, let popup, wl_proxy_get_version(popup) >= 3, let shell = owner.shell else {
            throw MadoError.operationUnavailable("Wayland popup reposition")
        }
        let positioner = try Self.makePositioner(options, shell: shell, size: logicalSize.physical(at: 1))
        popupToken &+= 1
        xdg_popup_reposition(popup, positioner, popupToken)
        xdg_positioner_destroy(positioner)
    }

    func configureSurface(_ serial: UInt32) {
        xdg_surface_ack_configure(role, serial)
        let previous = logicalSize
        if let configuredSize { logicalSize = configuredSize }
        self.configuredSize = nil
        let needsResize = !isConfigured || logicalSize != previous
        isConfigured = true
        updateFrame()
        applySizeLimits()
        setWindowGeometry()
        if needsResize { emit(.surfaceResized(surfaceSize)) }
        requestRedraw()
    }

    func enterOutput(_ handle: OpaquePointer?) {
        guard let handle, !enteredOutputs.contains(handle) else { return }
        enteredOutputs.append(handle)
        if preferredScale == nil { setScale(currentMonitor?.scaleFactor ?? 1) }
    }

    func leaveOutput(_ handle: OpaquePointer?) {
        enteredOutputs.removeAll { $0 == handle }
        if preferredScale == nil { setScale(currentMonitor?.scaleFactor ?? 1) }
    }

    func outputChanged(_ handle: OpaquePointer) {
        if preferredScale == nil, enteredOutputs.contains(handle) { setScale(currentMonitor?.scaleFactor ?? 1) }
    }

    func fractionalPreference(_ units: UInt32) {
        guard units > 0 else { return }
        let value = Double(units) / 120
        preferredScale = value
        setScale(value)
    }

    private func setScale(_ value: Double) {
        guard value != scaleFactor else { return }
        scaleFactor = value
        owner.updateIME(for: self)
        if wl_proxy_get_version(surface) >= 3 { wl_surface_set_buffer_scale(surface, viewport == nil ? Int32(value) : 1) }
        if isConfigured { updateFrame() }
        setWindowGeometry()
        applySizeLimits()
        emit(.scaleFactorChanged(value))
        emit(.surfaceResized(surfaceSize))
        requestRedraw()
    }

    private func applySizeLimits() {
        guard let toplevel else { return }
        let minSize = limit(minimum)
        let maxSize = limit(maximum)
        let insets = clientFrame?.insets ?? WaylandFrame.Insets()
        xdg_toplevel_set_min_size(toplevel, withInset(minSize.width, insets.x), withInset(minSize.height, insets.y))
        xdg_toplevel_set_max_size(toplevel, maxSize.width == 0 ? 0 : withInset(max(minSize.width, maxSize.width), insets.x),
                                  maxSize.height == 0 ? 0 : withInset(max(minSize.height, maxSize.height), insets.y))
    }

    private func withInset(_ dimension: Int32, _ inset: Int32) -> Int32 {
        dimension == 0 ? 0 : Int32(clamping: Int64(dimension) + Int64(inset))
    }

    private func limit(_ constraint: SurfaceSize?) -> (width: Int32, height: Int32) {
        if !isResizable {
            let size = logicalSize.physical(at: 1)
            return (Int32(clamping: size.width), Int32(clamping: size.height))
        }
        guard let constraint else { return (0, 0) }
        let size = constraint.physical(at: scaleFactor).logical(at: scaleFactor).physical(at: 1)
        return (Int32(clamping: size.width), Int32(clamping: size.height))
    }

    private func setWindowGeometry() {
        let size = logicalSize.physical(at: 1)
        let width = max(1, Int32(clamping: size.width)), height = max(1, Int32(clamping: size.height))
        let insets = clientFrame?.insets ?? WaylandFrame.Insets()
        xdg_surface_set_window_geometry(role, -insets.border, -insets.top, withInset(width, insets.x), withInset(height, insets.y))
        if let viewport { wp_viewport_set_destination(viewport, width, height) }
    }

    func emit(_ event: WindowEvent) { events(event) }

    private func configureExtensions() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let toplevel, let manager = owner.protocolObject("zxdg_decoration_manager_v1"),
           let decoration = zxdg_decoration_manager_v1_get_toplevel_decoration(manager, toplevel) {
            self.decoration = decoration
            zxdg_toplevel_decoration_v1_add_listener(decoration, decorationListener, context)
            updateDecoration()
        }
        if let fraction = owner.protocolObject("wp_fractional_scale_manager_v1"),
           let viewporter = owner.protocolObject("wp_viewporter"),
           let viewport = wp_viewporter_get_viewport(viewporter, surface) {
            self.viewport = viewport
            if let scale = wp_fractional_scale_manager_v1_get_fractional_scale(fraction, surface) {
                fractionalScale = scale
                wp_fractional_scale_v1_add_listener(scale, fractionListener, context)
            } else {
                wp_viewport_destroy(viewport)
                self.viewport = nil
            }
        }
    }

    private func updateDecoration() {
        guard let decoration else { return }
        let mode = requestedDecoration && !preferClientDecorations
            ? ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE : ZXDG_TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE
        zxdg_toplevel_decoration_v1_set_mode(decoration, UInt32(mode.rawValue))
    }

    func decorationConfigured(_ mode: UInt32) { decorationMode = mode }

    func setTheme(_ theme: WindowTheme?) {
        guard isAlive else { return }
        preferredTheme = theme
        if isConfigured { updateFrame() }
    }

    func setCapabilities(_ capabilities: Set<UInt32>) { windowCapabilities = capabilities }

    private func prepareFrame() {
        let clientSide = decoration == nil || decorationMode == UInt32(ZXDG_TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE.rawValue)
        let visible = toplevel != nil && requestedDecoration && clientSide && !isFullscreen && isVisible
        if visible && clientFrame == nil { clientFrame = WaylandFrame(owner: owner, window: self) }
        clientFrame?.setInsets(visible: visible, resizable: isResizable && !isMaximized)
    }

    private func updateFrame() {
        prepareFrame()
        guard let clientFrame else { return }
        let size = logicalSize.physical(at: 1)
        let supportsMaximize = windowCapabilities?.contains(UInt32(XDG_TOPLEVEL_WM_CAPABILITIES_MAXIMIZE.rawValue)) ?? true
        let supportsMinimize = windowCapabilities?.contains(UInt32(XDG_TOPLEVEL_WM_CAPABILITIES_MINIMIZE.rawValue)) ?? true
        let buttons: Int32 = 1 | (isResizable && supportsMaximize ? 2 : 0) | (supportsMinimize ? 4 : 0)
        clientFrame.update(width: min(Int32(clamping: size.width), Int32.max - 12), height: Int32(clamping: size.height),
                           scale: scaleFactor, title: title, buttons: buttons, dark: preferredTheme == .dark, active: configuredActive)
    }

    func frameAction(_ side: WaylandFrame.Side, x: Int32, y: Int32) -> WaylandFrame.Action? {
        clientFrame?.action(on: side, x: x, y: y)
    }

    func framePress(_ side: WaylandFrame.Side, x: Int32, y: Int32, button: UInt32, seat: OpaquePointer, serial: UInt32) {
        guard isAlive, let toplevel else { return }
        if button == 0x111 {
            let insets = clientFrame?.insets ?? WaylandFrame.Insets()
            xdg_toplevel_show_window_menu(toplevel, seat, serial, x / 256 - insets.border, y / 256 - insets.top)
            return
        }
        guard button == 0x110, let action = frameAction(side, x: x, y: y) else { return }
        switch action {
        case .close: requestClose()
        case .maximize: setMaximized(!isMaximized)
        case .minimize: setMinimized(true)
        case .move: xdg_toplevel_move(toplevel, seat, serial)
        case .resize(let direction): resize(toplevel, direction: direction, seat: seat, serial: serial)
        }
    }

    func setMinSurfaceSize(_ size: SurfaceSize?) {
        guard isAlive else { return }
        minimum = size
        applySizeLimits()
        wl_surface_commit(surface)
    }

    func setMaxSurfaceSize(_ size: SurfaceSize?) {
        guard isAlive else { return }
        maximum = size
        applySizeLimits()
        wl_surface_commit(surface)
    }

    func prePresentNotify() {
        guard isAlive && isVisible && isConfigured, frameCallback == nil, let callback = wl_surface_frame(surface) else { return }
        frameCallback = callback
        wl_callback_add_listener(callback, frameListener, Unmanaged.passUnretained(self).toOpaque())
    }

    func frameReady() {
        if let frameCallback { wl_callback_destroy(frameCallback) }
        frameCallback = nil
        if redrawPending { redrawPending = false; requestRedraw() }
    }

    func cancelPresentNotify() { frameReady() }

    func startWindowDrag(_ direction: ResizeDirection?) throws {
        guard isAlive, let toplevel, let seat = owner.seat, let serial = seat.actionSerial(for: surface) else {
            throw MadoError.operationUnavailable("Wayland window move/resize requires a pressed pointer or finger")
        }
        if let direction { resize(toplevel, direction: direction, seat: seat.handle, serial: serial) }
        else { xdg_toplevel_move(toplevel, seat.handle, serial) }
    }

    private func resize(_ toplevel: OpaquePointer, direction: ResizeDirection, seat: OpaquePointer, serial: UInt32) {
        let edge = switch direction {
            case .north: XDG_TOPLEVEL_RESIZE_EDGE_TOP
            case .northEast: XDG_TOPLEVEL_RESIZE_EDGE_TOP_RIGHT
            case .east: XDG_TOPLEVEL_RESIZE_EDGE_RIGHT
            case .southEast: XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT
            case .south: XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM
            case .southWest: XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_LEFT
            case .west: XDG_TOPLEVEL_RESIZE_EDGE_LEFT
            case .northWest: XDG_TOPLEVEL_RESIZE_EDGE_TOP_LEFT
        }
        xdg_toplevel_resize(toplevel, seat, serial, UInt32(edge.rawValue))
    }

    func showWindowMenu(at position: PhysicalPosition) throws {
        guard isAlive, let toplevel, let seat = owner.seat, let serial = seat.actionSerial(for: surface) else {
            throw MadoError.operationUnavailable("Wayland window menu requires a pressed pointer or finger")
        }
        xdg_toplevel_show_window_menu(toplevel, seat.handle, serial,
                                      Int32(Double(position.x) / scaleFactor), Int32(Double(position.y) / scaleFactor))
    }

    func setCursorHitTest(_ enabled: Bool) throws {
        guard isAlive, let compositor = owner.compositor else { throw MadoError.eventLoopInactive }
        if enabled { wl_surface_set_input_region(surface, nil) }
        else {
            guard let empty = wl_compositor_create_region(compositor) else { throw MadoError.displayUnavailable }
            wl_surface_set_input_region(surface, empty)
            wl_region_destroy(empty)
        }
        wl_surface_commit(surface)
    }

    func setCursorGrab(_ mode: CursorGrabMode) throws {
        guard isAlive else { throw MadoError.eventLoopInactive }
        if mode == .none { clearGrab(); return }
        if mode == .confined && confinedPointer != nil || mode == .locked && lockedPointer != nil { return }
        guard let manager = owner.protocolObject("zwp_pointer_constraints_v1"), let pointer = owner.seat?.pointer else {
            throw MadoError.operationUnavailable("Wayland pointer constraints")
        }
        clearGrab()
        let persistent = UInt32(ZWP_POINTER_CONSTRAINTS_V1_LIFETIME_PERSISTENT.rawValue)
        if mode == .locked, let lock = zwp_pointer_constraints_v1_lock_pointer(manager, surface, pointer, nil, persistent) {
            lockedPointer = lock
            zwp_locked_pointer_v1_add_listener(lock, lockedListener, nil)
        } else if mode == .confined, let confinement = zwp_pointer_constraints_v1_confine_pointer(manager, surface, pointer, nil, persistent) {
            confinedPointer = confinement
            zwp_confined_pointer_v1_add_listener(confinement, confinedListener, nil)
        } else { throw MadoError.displayUnavailable }
    }

    func clearGrab() {
        if let lockedPointer { zwp_locked_pointer_v1_destroy(lockedPointer) }
        if let confinedPointer { zwp_confined_pointer_v1_destroy(confinedPointer) }
        lockedPointer = nil
        confinedPointer = nil
    }

    func setCursorPosition(_ position: PhysicalPosition) throws {
        guard let lockedPointer else { throw MadoError.operationUnavailable("Wayland cursor position requires pointer lock") }
        zwp_locked_pointer_v1_set_cursor_position_hint(lockedPointer,
            Int32(clamping: Int64(Double(position.x) * 256 / scaleFactor)),
            Int32(clamping: Int64(Double(position.y) * 256 / scaleFactor)))
        wl_surface_commit(surface)
    }

    func requestActivationToken(_ deliver: @escaping (String?) -> Void) throws {
        guard isAlive, let manager = owner.protocolObject("xdg_activation_v1"),
              let handle = xdg_activation_v1_get_activation_token(manager) else {
            throw MadoError.operationUnavailable("Wayland xdg-activation")
        }
        let previous = activation
        let request = WaylandActivation(handle: handle, deliver: deliver)
        activation = request
        xdg_activation_token_v1_set_surface(handle, surface)
        xdg_activation_token_v1_set_app_id(handle, appID)
        if let seat = owner.seat, let serial = seat.latestActivationSerial(for: surface) {
            xdg_activation_token_v1_set_serial(handle, serial, seat.handle)
        }
        xdg_activation_token_v1_commit(handle)
        previous?.close()
    }

    func activate(with token: String?) throws {
        guard isAlive, let manager = owner.protocolObject("xdg_activation_v1") else {
            throw MadoError.operationUnavailable("Wayland xdg-activation")
        }
        if let token { xdg_activation_v1_activate(manager, token, surface) }
        else { try requestActivationToken { [weak self] value in if let value { try? self?.activate(with: value) } } }
    }
}

private final class WaylandActivation {
    private var handle: OpaquePointer?
    private var deliver: ((String?) -> Void)?
    init(handle: OpaquePointer, deliver: @escaping (String?) -> Void) {
        self.handle = handle
        self.deliver = deliver
        xdg_activation_token_v1_add_listener(handle, activationListener, Unmanaged.passUnretained(self).toOpaque())
    }
    func done(_ token: String?) {
        if let handle { xdg_activation_token_v1_destroy(handle) }
        handle = nil
        let completion = deliver
        deliver = nil
        completion?(token)
    }
    func close() { done(nil) }
}

nonisolated(unsafe) private let activationListener = waylandListener(xdg_activation_token_v1_listener(
    done: { context, _, token in
        guard let context else { return }
        let request = Unmanaged<WaylandActivation>.fromOpaque(context).takeUnretainedValue()
        let value = token.map { String(cString: $0) }
        request.done(value)
    }
))

nonisolated(unsafe) private let decorationListener = waylandListener(zxdg_toplevel_decoration_v1_listener(configure: { context, _, mode in
    withWindow(context) { $0.decorationConfigured(mode) }
}))
nonisolated(unsafe) private let fractionListener = waylandListener(wp_fractional_scale_v1_listener(
    preferred_scale: { context, _, units in withWindow(context) { $0.fractionalPreference(units) } }
))
nonisolated(unsafe) private let frameListener = waylandListener(wl_callback_listener(done: { context, _, _ in
    withWindow(context) { $0.frameReady() }
}))
nonisolated(unsafe) private let lockedListener = waylandListener(zwp_locked_pointer_v1_listener(locked: { _, _ in }, unlocked: { _, _ in }))
nonisolated(unsafe) private let confinedListener = waylandListener(zwp_confined_pointer_v1_listener(confined: { _, _ in }, unconfined: { _, _ in }))

private func withWindow(_ context: UnsafeMutableRawPointer?, _ action: (WaylandWindow) -> Void) {
    guard let context else { return }
    let window = Unmanaged<WaylandWindow>.fromOpaque(context).takeUnretainedValue()
    action(window)
}

nonisolated(unsafe) private let waylandSurfaceListener = {
    var callbacks = wl_surface_listener()
    callbacks.enter = { context, _, output in
        let address = output.map { UInt(bitPattern: $0) } ?? 0
        withWindow(context) { $0.enterOutput(OpaquePointer(bitPattern: address)) }
    }
    callbacks.leave = { context, _, output in
        let address = output.map { UInt(bitPattern: $0) } ?? 0
        withWindow(context) { $0.leaveOutput(OpaquePointer(bitPattern: address)) }
    }
    return waylandListener(callbacks)
}()

nonisolated(unsafe) private let xdgSurfaceListener = waylandListener(xdg_surface_listener(
    configure: { context, _, serial in withWindow(context) { $0.configureSurface(serial) } }
))

nonisolated(unsafe) private let xdgPopupListener = waylandListener(xdg_popup_listener(
    configure: { context, _, x, y, width, height in
        withWindow(context) { $0.configurePopup(x: x, y: y, width: width, height: height) }
    },
    popup_done: { context, _ in withWindow(context) { $0.requestClose() } },
    repositioned: { _, _, _ in }
))

nonisolated(unsafe) private let xdgToplevelListener = waylandListener(xdg_toplevel_listener(
    configure: { context, _, width, height, values in
        let count = (values?.pointee.size ?? 0) / MemoryLayout<UInt32>.size
        let pointer = values?.pointee.data?.assumingMemoryBound(to: UInt32.self)
        let states = Set(UnsafeBufferPointer(start: pointer, count: count))
        withWindow(context) { $0.configureToplevel(width: width, height: height, states: states) }
    },
    close: { context, _ in withWindow(context) { $0.requestClose() } },
    configure_bounds: { _, _, _, _ in },
    wm_capabilities: { context, _, values in
        let count = (values?.pointee.size ?? 0) / MemoryLayout<UInt32>.size
        let pointer = values?.pointee.data?.assumingMemoryBound(to: UInt32.self)
        let capabilities = Set(UnsafeBufferPointer(start: pointer, count: count))
        withWindow(context) { $0.setCapabilities(capabilities) }
    }
))

extension WaylandWindow: NativeWindow {}
#endif
