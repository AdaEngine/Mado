#if os(Linux)
import CWayland
import Foundation
import Glibc

final class WaylandEventLoop: LinuxTransferBackend {
    private let wakeSignal: LinuxWakeSignal
    private(set) var display: OpaquePointer?
    private var registry: OpaquePointer?
    private(set) var compositor: OpaquePointer?
    private(set) var shell: OpaquePointer?
    private(set) var sharedMemory: OpaquePointer?
    private(set) var subcompositor: OpaquePointer?
    private(set) var seat: WaylandSeat?
    private var extensions: [String: (id: UInt32, handle: OpaquePointer)] = [:]
    private var deviceReceiver: ((DeviceID, DeviceEvent) -> Void)?
    private var imeManagerV1: OpaquePointer?
    private var imeManagerV3: OpaquePointer?
    private var ime: WaylandIME?
    private var receivedInitialGlobals = false
    private var dataManager: OpaquePointer?
    private var clipboard: WaylandDataTransfer?
    private var outputs: [UInt32: WaylandOutput] = [:]
    private var windows: [OpaquePointer: WaylandWindow] = [:]
    private var frameSurfaces: [OpaquePointer: (WaylandWindow, WaylandFrame.Side)] = [:]

    init() throws { wakeSignal = try LinuxWakeSignal() }

    static var isAvailable: Bool {
        guard let display = wl_display_connect(nil) else { return false }
        wl_display_disconnect(display)
        return true
    }

    var proxy: EventLoopProxy {
        let signal = wakeSignal
        return EventLoopProxy { signal.signal() }
    }

    func begin() throws {
        guard let display = wl_display_connect(nil) else { throw MadoError.displayUnavailable }
        self.display = display
        guard let registry = wl_display_get_registry(display) else { end(); throw MadoError.displayUnavailable }
        self.registry = registry
        wl_registry_add_listener(registry, waylandRegistryListener, Unmanaged.passUnretained(self).toOpaque())
        guard wl_display_roundtrip(display) >= 0, compositor != nil, shell != nil else {
            end()
            throw MadoError.operationUnavailable("Wayland xdg-shell")
        }
        receivedInitialGlobals = true
        attachIME()
        if wl_display_roundtrip(display) < 0 { end(); throw MadoError.displayUnavailable }
    }

    func end() {
        clipboard?.close()
        clipboard = nil
        ime?.destroy()
        ime = nil
        if let imeManagerV1 { zwp_text_input_manager_v1_destroy(imeManagerV1) }
        if let imeManagerV3 { zwp_text_input_manager_v3_destroy(imeManagerV3) }
        imeManagerV1 = nil
        imeManagerV3 = nil
        receivedInitialGlobals = false
        seat?.destroy()
        seat = nil
        let names = Array(extensions.keys)
        for name in names { removeExtension(name) }
        deviceReceiver = nil
        for output in outputs.values { output.destroy() }
        outputs.removeAll()
        if let shell { xdg_wm_base_destroy(shell) }
        if let dataManager { wl_data_device_manager_destroy(dataManager) }
        if let sharedMemory { wl_shm_destroy(sharedMemory) }
        if let subcompositor { wl_subcompositor_destroy(subcompositor) }
        if let compositor { wl_compositor_destroy(compositor) }
        if let registry { wl_registry_destroy(registry) }
        if let display {
            _ = wl_display_flush(display)
            wl_display_disconnect(display)
        }
        shell = nil
        dataManager = nil
        sharedMemory = nil
        subcompositor = nil
        compositor = nil
        registry = nil
        display = nil
    }

    func wait(timeout: Duration?) throws { try readEvents(timeout: timeout) }

    func pumpEvents() -> Bool {
        guard let display, wl_display_dispatch_pending(display) >= 0 else { return false }
        do { try readEvents(timeout: .zero) } catch { return false }
        guard wl_display_dispatch_pending(display) >= 0 else { return false }
        clipboard?.advanceTransfers()
        seat?.emitRepeatIfReady()
        return true
    }

    private func readEvents(timeout: Duration?) throws {
        guard let display, wl_display_prepare_read(display) == 0 else { return }
        var reading = true
        defer { if reading { wl_display_cancel_read(display) } }
        let flushed = wl_display_flush(display)
        if flushed < 0 && errno != EAGAIN { throw x11Error("wl_display_flush") }
        let transfer = clipboard?.timeUntilExpiration.map { min($0, timeout ?? $0) } ?? timeout
        let effectiveTimeout = seat?.timeUntilRepeat.map { min($0, transfer ?? $0) } ?? transfer
        let milliseconds: Int32
        if let timeout = effectiveTimeout {
            let parts = timeout.components
            milliseconds = Int32(min(Double(Int32.max), max(0, (Double(parts.seconds) * 1_000
                                                             + Double(parts.attoseconds) / 1e15).rounded(.up))))
        } else { milliseconds = -1 }
        let displayEvents = Int16(flushed < 0 ? POLLIN | POLLOUT : POLLIN)
        var descriptors = [
            pollfd(fd: wl_display_get_fd(display), events: displayEvents, revents: 0),
            pollfd(fd: wakeSignal.descriptor, events: Int16(POLLIN), revents: 0),
        ]
        if let clipboard { descriptors += clipboard.pollDescriptors }
        let descriptorCount = nfds_t(descriptors.count)
        let result = poll(&descriptors, descriptorCount, milliseconds)
        if result < 0 && errno != EINTR { throw x11Error("poll") }
        if descriptors[0].revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { throw MadoError.displayUnavailable }
        if descriptors[0].revents & Int16(POLLIN) != 0 {
            reading = false
            if wl_display_read_events(display) < 0 { throw x11Error("wl_display_read_events") }
        }
    }

    func takeWakeUp() -> Bool { wakeSignal.take() }

    func makeWindow(_ attributes: WindowAttributes, parent: (any LinuxWindowControls)?,
                    events: @escaping (WindowEvent) -> Void) throws -> any LinuxWindowControls & NativeWindow {
        let window = try WaylandWindow(owner: self, attributes: attributes, parent: parent as? WaylandWindow, events: events)
        windows[window.surface] = window
        return window
    }

    func destroyChildren(of surface: OpaquePointer) {
        for window in Array(windows.values) where window.parentSurface == surface { window.destroy() }
    }

    func forgetWindow(_ surface: OpaquePointer) {
        clipboard?.forgetWindow(surface)
        ime?.forgetWindow(surface)
        seat?.forgetWindow(surface)
        windows.removeValue(forKey: surface)
    }

    func window(_ surface: OpaquePointer?) -> WaylandWindow? { surface.flatMap { windows[$0] } }

    func registerFrame(_ surface: OpaquePointer, window: WaylandWindow, side: WaylandFrame.Side) {
        frameSurfaces[surface] = (window, side)
    }

    func forgetFrame(_ surface: OpaquePointer) {
        seat?.forgetFrame(surface)
        frameSurfaces.removeValue(forKey: surface)
    }

    func frame(_ surface: OpaquePointer?) -> (WaylandWindow, WaylandFrame.Side)? {
        surface.flatMap { frameSurfaces[$0] }
    }

    func availableMonitors() -> [Monitor] { outputs.values.compactMap(\.monitor).sorted { $0.name < $1.name } }

    func monitor(_ handle: OpaquePointer?) -> Monitor? {
        outputs.values.first(where: { $0.handle == handle })?.monitor
    }

    func output(for monitor: Monitor) -> OpaquePointer? {
        outputs.values.first(where: { $0.monitor == monitor })?.handle
    }

    func setClipboardText(_ text: String) throws {
        guard let clipboard else { throw MadoError.operationUnavailable("Wayland clipboard write") }
        try clipboard.setText(text)
    }

    func readClipboardText(_ reply: @escaping LinuxTextReply) {
        guard let clipboard else { reply(.failure(.operationUnavailable("Wayland clipboard read"))); return }
        clipboard.requestText(reply)
    }

    func setSelectionItems(_ items: [String: Data], selection: LinuxSelection) throws {
        guard let clipboard else { throw MadoError.operationUnavailable("Wayland clipboard write") }
        try clipboard.setItems(items, selection: selection)
    }

    func requestSelectionFormats(_ selection: LinuxSelection, _ reply: @escaping LinuxFormatsReply) {
        guard let clipboard, selection == .clipboard || clipboard.hasPrimary else {
            reply(.failure(.operationUnavailable("Wayland selection"))); return
        }
        reply(.success(clipboard.formats(selection)))
    }

    func requestSelectionData(_ mimeType: String, selection: LinuxSelection, _ reply: @escaping LinuxDataReply) {
        guard let clipboard, selection == .clipboard || clipboard.hasPrimary else {
            reply(.failure(.operationUnavailable("Wayland selection"))); return
        }
        clipboard.requestData(mimeType, selection: selection, reply)
    }

    func startDrag(window: any LinuxWindowControls, payload: LinuxDragPayload, actions: LinuxDragActions,
                   preferred: LinuxDragAction, icon: LinuxDragIcon?, _ reply: @escaping LinuxDragReply) throws {
        guard let clipboard, let window = window as? WaylandWindow, window.nativeHandle != nil,
              let serial = seat?.actionSerial(for: window.surface) else {
            throw MadoError.operationUnavailable("Wayland drag requires a pointer press or touch-down")
        }
        try clipboard.startDrag(surface: window.surface, serial: serial, payload: payload, actions: actions,
                                preferred: preferred, icon: icon, reply: reply)
    }

    func cancelDrag() { clipboard?.cancelDrag() }

    func resolveDragAction(_ id: UUID, action: LinuxDragAction?) throws {
        guard let clipboard else { throw MadoError.operationUnavailable("Wayland drag and drop") }
        try clipboard.resolveDragAction(id, action: action)
    }

    func requestDragData(_ id: UUID, mime: String, _ reply: @escaping LinuxDataReply) {
        guard let clipboard else { reply(.success(nil)); return }
        clipboard.requestDragData(id, mime: mime, reply)
    }

    func recordInput(_ serial: UInt32) { clipboard?.recordInput(serial) }
    func updateCursor(for window: WaylandWindow) { seat?.updateCursor(for: window) }
    func protocolObject(_ name: String) -> OpaquePointer? { extensions[name]?.handle }
    func listenToDevices(_ policy: DeviceEventPolicy, _ emit: @escaping (DeviceID, DeviceEvent) -> Void) throws {
        guard policy != .always else { throw MadoError.operationUnavailable("Global device input on Wayland") }
        if policy == .whenFocused && protocolObject("zwp_relative_pointer_manager_v1") == nil {
            throw MadoError.operationUnavailable("Wayland relative pointer protocol")
        }
        deviceReceiver = policy == .never ? nil : emit
        seat?.refreshRelativePointer()
    }

    var receivesDeviceEvents: Bool { deviceReceiver != nil }
    func relativeMotion(x: Double, y: Double, seat: UInt32) {
        deviceReceiver?(DeviceID(UInt(seat)), .mouseMotion(x: x, y: y))
    }

    func pointerDeviceRemoved() {
        for window in windows.values { window.clearGrab() }
    }
    var hasIME: Bool { ime != nil }
    func updateIME(for window: WaylandWindow) {
        ime?.update(focus: seat?.keyboardFocus, changed: window.surface)
    }

    func keyboardFocusChanged(_ surface: OpaquePointer?) { ime?.update(focus: surface, changed: nil) }

    func bindGlobal(_ registry: OpaquePointer, name: UInt32, interface: String, version: UInt32) {
        switch interface {
        case "wl_compositor" where compositor == nil:
            compositor = mado_wl_bind_compositor(registry, name, min(version, 4))
        case "wl_subcompositor" where subcompositor == nil:
            subcompositor = mado_wl_bind_subcompositor(registry, name)
        case "xdg_wm_base" where shell == nil:
            if let shell = mado_wl_bind_shell(registry, name, min(version, 6)) {
                self.shell = shell
                xdg_wm_base_add_listener(shell, waylandShellListener, nil)
            }
        case "wl_output":
            if let output = mado_wl_bind_output(registry, name, min(version, 4)) {
                outputs[name] = WaylandOutput(owner: self, handle: output, id: name)
            }
        case "wl_seat" where seat == nil:
            if let handle = mado_wl_bind_seat(registry, name, min(version, 5)) {
                seat = WaylandSeat(owner: self, handle: handle, id: name)
                seat?.refreshTablet()
                attachClipboard()
                attachIME()
            }
        case "zwp_text_input_manager_v1" where imeManagerV1 == nil:
            imeManagerV1 = mado_wl_bind_ime_v1(registry, name)
            attachIME()
        case "zwp_text_input_manager_v3" where imeManagerV3 == nil:
            imeManagerV3 = mado_wl_bind_ime_v3(registry, name)
            attachIME()
        case "wl_data_device_manager" where dataManager == nil:
            dataManager = mado_wl_bind_data_manager(registry, name, min(version, 3))
            attachClipboard()
        case "wl_shm" where sharedMemory == nil:
            if let sharedMemory = mado_wl_bind_shm(registry, name) {
                self.sharedMemory = sharedMemory
                wl_shm_add_listener(sharedMemory, waylandShmListener, nil)
            }
        default:
            if extensions[interface] == nil, let handle = mado_wl_bind_extension(registry, name, interface, version) {
                extensions[interface] = (name, OpaquePointer(handle))
                if interface == "zwp_relative_pointer_manager_v1" { seat?.refreshRelativePointer() }
                if interface == "zwp_primary_selection_device_manager_v1" { attachClipboard() }
                if interface == "zwp_pointer_gestures_v1" { seat?.refreshGestures() }
                if interface == "zwp_tablet_manager_v2" { seat?.refreshTablet() }
            }
        }
    }

    func removeGlobal(_ name: UInt32) {
        if let key = extensions.first(where: { $0.value.id == name })?.key { removeExtension(key) }
        if let output = outputs.removeValue(forKey: name) {
            for window in windows.values { window.leaveOutput(output.handle) }
            output.destroy()
        }
        if seat?.id == name {
            clipboard?.close()
            clipboard = nil
            ime?.destroy()
            ime = nil
            seat?.destroy()
            seat = nil
        }
    }

    private func removeExtension(_ name: String) {
        guard let entry = extensions.removeValue(forKey: name) else { return }
        switch name {
        case "wp_viewporter": wp_viewporter_destroy(entry.handle)
        case "wp_fractional_scale_manager_v1": wp_fractional_scale_manager_v1_destroy(entry.handle)
        case "zxdg_decoration_manager_v1": zxdg_decoration_manager_v1_destroy(entry.handle)
        case "zwp_pointer_constraints_v1": zwp_pointer_constraints_v1_destroy(entry.handle)
        case "zwp_relative_pointer_manager_v1": zwp_relative_pointer_manager_v1_destroy(entry.handle)
        case "xdg_activation_v1": xdg_activation_v1_destroy(entry.handle)
        case "xdg_wm_dialog_v1": xdg_wm_dialog_v1_destroy(entry.handle)
        case "zwp_pointer_gestures_v1":
            seat?.refreshGestures()
            if wl_proxy_get_version(entry.handle) >= 2 { zwp_pointer_gestures_v1_release(entry.handle) }
            else { zwp_pointer_gestures_v1_destroy(entry.handle) }
        case "zwp_tablet_manager_v2":
            seat?.refreshTablet()
            zwp_tablet_manager_v2_destroy(entry.handle)
        case "zwp_primary_selection_device_manager_v1":
            clipboard?.detachPrimary()
            zwp_primary_selection_device_manager_v1_destroy(entry.handle)
        default: break
        }
    }

    func outputChanged(_ output: OpaquePointer) {
        for window in windows.values { window.outputChanged(output) }
    }

    private func attachIME() {
        guard receivedInitialGlobals, let seat, ime == nil else { return }
        if let imeManagerV3, let handle = zwp_text_input_manager_v3_get_text_input(imeManagerV3, seat.handle) {
            ime = WaylandIME(owner: self, seat: seat.handle, protocol: .v3(handle))
        } else if let imeManagerV1, let handle = zwp_text_input_manager_v1_create_text_input(imeManagerV1) {
            ime = WaylandIME(owner: self, seat: seat.handle, protocol: .v1(handle))
        }
    }

    private func attachClipboard() {
        if let dataManager, let seat {
            if clipboard == nil {
                clipboard = WaylandDataTransfer(owner: self, manager: dataManager, seat: seat.handle)
            }
            if let manager = protocolObject("zwp_primary_selection_device_manager_v1") {
                clipboard?.attachPrimary(manager, seat: seat.handle)
            }
        }
    }
}

extension WaylandEventLoop: NativeEventLoop {}

func waylandListener<T>(_ callbacks: T) -> UnsafePointer<T> {
    // libwayland keeps the listener table pointer for the lifetime of the proxy.
    let pointer = UnsafeMutablePointer<T>.allocate(capacity: 1)
    pointer.initialize(to: callbacks)
    return UnsafePointer(pointer)
}

nonisolated(unsafe) private let waylandRegistryListener = waylandListener(wl_registry_listener(
    global: { context, registry, name, interface, version in
        guard let context, let registry, let interface else { return }
        let loop = Unmanaged<WaylandEventLoop>.fromOpaque(context).takeUnretainedValue()
        let address = UInt(bitPattern: registry)
        let interfaceName = String(cString: interface)
        loop.bindGlobal(OpaquePointer(bitPattern: address)!, name: name,
                                                   interface: interfaceName, version: version)
    },
    global_remove: { context, _, name in
        guard let context else { return }
        let loop = Unmanaged<WaylandEventLoop>.fromOpaque(context).takeUnretainedValue()
        loop.removeGlobal(name)
    }
))

nonisolated(unsafe) private let waylandShellListener = waylandListener(xdg_wm_base_listener(
    ping: { _, shell, serial in xdg_wm_base_pong(shell, serial) }
))

nonisolated(unsafe) private let waylandShmListener = waylandListener(wl_shm_listener(format: { _, _, _ in }))

private final class WaylandOutput {
    unowned let owner: WaylandEventLoop
    let handle: OpaquePointer
    var name: String
    var x: Int32 = 0
    var y: Int32 = 0
    var width: UInt32 = 0
    var height: UInt32 = 0
    var refresh: UInt32 = 0
    var scale: Double = 1

    init(owner: WaylandEventLoop, handle: OpaquePointer, id: UInt32) {
        self.owner = owner
        self.handle = handle
        name = "Wayland output \(id)"
        wl_output_add_listener(handle, waylandOutputListener, Unmanaged.passUnretained(self).toOpaque())
    }

    var monitor: Monitor? {
        guard width > 0 && height > 0 else { return nil }
        return Monitor(name: name, position: PhysicalPosition(x: x, y: y),
                       size: PhysicalSize(width: width, height: height), scaleFactor: scale,
                       refreshRateMillihertz: refresh > 0 ? refresh : nil, isPrimary: false)
    }

    func destroy() {
        if wl_proxy_get_version(handle) >= 3 { wl_output_release(handle) }
        else { wl_output_destroy(handle) }
    }
}

private func withOutput(_ context: UnsafeMutableRawPointer?, _ action: (WaylandOutput) -> Void) {
    guard let context else { return }
    let output = Unmanaged<WaylandOutput>.fromOpaque(context).takeUnretainedValue()
    action(output)
}

nonisolated(unsafe) private let waylandOutputListener = waylandListener(wl_output_listener(
    geometry: { context, _, x, y, _, _, _, _, _, _ in
        withOutput(context) { $0.x = x; $0.y = y }
    },
    mode: { context, _, flags, width, height, refresh in
        guard flags & UInt32(WL_OUTPUT_MODE_CURRENT.rawValue) != 0 else { return }
        withOutput(context) { $0.width = UInt32(clamping: width); $0.height = UInt32(clamping: height); $0.refresh = UInt32(clamping: refresh) }
    },
    done: { context, _ in withOutput(context) { $0.owner.outputChanged($0.handle) } },
    scale: { context, _, scale in withOutput(context) { $0.scale = Double(max(1, scale)) } },
    name: { context, _, name in
        guard let name else { return }
        let value = String(cString: name)
        withOutput(context) { $0.name = value }
    },
    description: { _, _, _ in }
))
#endif
