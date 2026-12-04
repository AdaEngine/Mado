#if os(Linux)
import CX11
import Foundation
import Glibc

final class LinuxWakeSignal: Sendable {
    let descriptor: Int32

    init() throws {
        descriptor = eventfd(0, Int32(EFD_CLOEXEC | EFD_NONBLOCK))
        guard descriptor >= 0 else { throw x11Error("eventfd") }
    }

    deinit { _ = Glibc.close(descriptor) }

    func signal() {
        var value: UInt64 = 1
        while Glibc.write(descriptor, &value, MemoryLayout<UInt64>.size) == -1 && errno == EINTR {}
    }

    func take() -> Bool {
        var value: UInt64 = 0
        var readCount: Int
        repeat {
            readCount = Glibc.read(descriptor, &value, MemoryLayout<UInt64>.size)
        } while readCount == -1 && errno == EINTR
        return readCount == MemoryLayout<UInt64>.size
    }
}

private let x11ThreadingEnabled = mado_x11_initialize_threads() != 0
private let x11InputMethodLock = NSLock()

final class X11EventLoop: LinuxTransferBackend {
    private let wakeSignal: LinuxWakeSignal
    private var connection: OpaquePointer?
    private var windows: [UInt: X11Window] = [:]
    private var atoms: [String: Atom] = [:]
    private var clipboard: X11Clipboard?
    private var fileDrop: X11FileDrop?
    private var inputExtension: Int32 = 0
    private var tabletInput: X11TabletInput?
    private(set) var supportsTouch = false
    private(set) var supportsSmoothScroll = false
    private var scrollAxes: [Int32: [MadoX11ScrollAxis]] = [:]
    private var devicePolicy: DeviceEventPolicy = .never
    private var deviceReceiver: ((DeviceID, DeviceEvent) -> Void)?
    private(set) var displayID = UUID()
    private var videoModesInUse: [RRCrtc: UInt] = [:]
    private(set) var inputMethod: XIM?
    private(set) var detectableRepeat = false

    init() throws { wakeSignal = try LinuxWakeSignal() }

    var proxy: EventLoopProxy {
        let signal = wakeSignal
        return EventLoopProxy { signal.signal() }
    }

    func begin() throws {
        guard x11ThreadingEnabled else { throw MadoError.operationUnavailable("Xlib thread support") }
        guard let display = XOpenDisplay(nil) else { throw MadoError.displayUnavailable }
        connection = display
        displayID = UUID()
        var supported: Int32 = 0
        XkbSetDetectableAutoRepeat(display, 1, &supported)
        detectableRepeat = supported != 0
        inputMethod = x11InputMethodLock.withLock { mado_x11_open_input_method(display) }
        var touch: Int32 = 0, scroll: Int32 = 0
        inputExtension = mado_x11_input_extension(display, &touch, &scroll)
        supportsTouch = touch != 0
        supportsSmoothScroll = scroll != 0
        if supportsSmoothScroll {
            tabletInput = X11TabletInput(display: display)
            for screen in 0..<XScreenCount(display) { _ = mado_x11_select_raw(display, XRootWindow(display, screen), 0) }
        }
        fileDrop = X11FileDrop(display: display)
    }

    func end() {
        devicePolicy = .never
        deviceReceiver = nil
        fileDrop?.cancel()
        clipboard?.close()
        clipboard = nil
        fileDrop = nil
        tabletInput = nil
        if let inputMethod { XCloseIM(inputMethod) }
        inputMethod = nil
        if let connection { XCloseDisplay(connection) }
        connection = nil
        atoms.removeAll()
        scrollAxes.removeAll()
        videoModesInUse.removeAll()
    }

    func wait(timeout: Duration?) throws {
        guard let connection, XPending(connection) == 0 else { return }
        let effectiveTimeout = [timeout, clipboard?.timeUntilExpiration, fileDrop?.timeUntilExpiration].compactMap { $0 }.min()
        let milliseconds: Int32
        if let timeout = effectiveTimeout {
            let (seconds, attoseconds) = timeout.components
            let duration = Double(seconds) * 1_000 + Double(attoseconds) / 1e15
            milliseconds = Int32(min(max(0, duration.rounded(.up)), Double(Int32.max)))
        } else {
            milliseconds = -1
        }
        var descriptors = [
            pollfd(fd: XConnectionNumber(connection), events: Int16(POLLIN), revents: 0),
            pollfd(fd: wakeSignal.descriptor, events: Int16(POLLIN), revents: 0),
        ]
        let result = poll(&descriptors, nfds_t(descriptors.count), milliseconds)
        if result < 0 && errno != EINTR { throw x11Error("poll") }
    }

    func pumpEvents() -> Bool {
        guard let connection else { return false }
        var event = XEvent()
        for _ in 0..<256 {
            guard XPending(connection) > 0 else { break }
            XNextEvent(connection, &event)
            fileDrop?.handleSource(&event)
            if clipboard?.handleEvent(&event) == true { continue }
            if XFilterEvent(&event, 0) != 0 { continue }
            if event.type == MappingNotify {
                XRefreshKeyboardMapping(&event.xmapping)
            } else if event.type == GenericEvent && inputExtension != 0 && event.xcookie.extension == inputExtension {
                dispatchInput(&event.xcookie, on: connection)
            } else if let window = windows[event.xany.window] {
                if event.type == ClientMessage, let fileDrop,
                   fileDrop.handle(&event.xclient, window: window, request: { [weak self, weak window] selection, target, time, reply in
                       guard let self, let window else { reply(.failure(.eventLoopInactive)); return }
                       do throws(MadoError) {
                           try self.openClipboard().requestDrop(on: window.id, selection: selection, target: target,
                                                                time: time, reply: reply)
                       }
                       catch { reply(.failure(error)) }
                   }) { continue }
                window.handleEvent(&event)
            }
        }
        clipboard?.expireRequests()
        fileDrop?.expire()
        return true
    }

    func listenToDevices(_ policy: DeviceEventPolicy, _ emit: @escaping (DeviceID, DeviceEvent) -> Void) throws {
        guard let connection else { throw MadoError.eventLoopInactive }
        guard inputExtension != 0 else {
            if policy == .never { return }
            throw MadoError.operationUnavailable("XInput2")
        }
        if (devicePolicy == .never) != (policy == .never) {
            for screen in 0..<XScreenCount(connection) {
                let result = mado_x11_select_raw(connection, XRootWindow(connection, screen), policy == .never ? 0 : 1)
                guard result == Success else { throw MadoError.systemCall("XISelectEvents", code: UInt32(bitPattern: result)) }
            }
            XFlush(connection)
        }
        devicePolicy = policy
        deviceReceiver = policy == .never ? nil : emit
    }

    private func dispatchInput(_ cookie: inout XGenericEventCookie, on display: OpaquePointer) {
        guard XGetEventData(display, &cookie) != 0 else { return }
        defer { XFreeEventData(display, &cookie) }
        guard let data = cookie.data else { return }
        switch cookie.evtype {
        case XI_TouchBegin, XI_TouchUpdate, XI_TouchEnd:
            let touch = data.assumingMemoryBound(to: XIDeviceEvent.self).pointee
            let phase: TouchPhase = cookie.evtype == XI_TouchBegin ? .started : cookie.evtype == XI_TouchUpdate ? .moved : .ended
            windows[touch.event]?.emitTouch(touch, phase: phase)
        case XI_HierarchyChanged:
            scrollAxes.removeAll()
            let hierarchy = data.assumingMemoryBound(to: XIHierarchyEvent.self).pointee
            for device in UnsafeBufferPointer(start: hierarchy.info, count: Int(hierarchy.num_info)) {
                let id = DeviceID(UInt(clamping: device.deviceid))
                if device.flags & (XIMasterAdded | XISlaveAdded) != 0 { deviceReceiver?(id, .added) }
                if device.flags & (XIMasterRemoved | XISlaveRemoved) != 0 {
                    tabletInput?.removeDevice(device.deviceid) { windows[$0] }
                    deviceReceiver?(id, .removed)
                }
            }
        case XI_DeviceChanged:
            let change = data.assumingMemoryBound(to: XIDeviceChangedEvent.self).pointee
            scrollAxes.removeValue(forKey: change.sourceid)
            scrollAxes.removeValue(forKey: change.deviceid)
            tabletInput?.updateDevice(change.sourceid)
        case XI_Enter, XI_Leave:
            let event = data.assumingMemoryBound(to: XIEnterEvent.self).pointee
            dispatchCrossing(event, on: display, entered: cookie.evtype == XI_Enter)
        case XI_Motion:
            let event = data.assumingMemoryBound(to: XIDeviceEvent.self).pointee
            fileDrop?.movePointer(on: event.event, x: Int32(clamping: Int64(event.root_x.rounded())),
                                  y: Int32(clamping: Int64(event.root_y.rounded())), time: event.time,
                                  modifiers: UInt32(bitPattern: event.mods.effective))
            guard let window = windows[event.event], event.flags & XIPointerEmulated == 0,
                  tabletInput?.handle(event, on: window, window: { windows[$0] }) != true else { return }
            dispatchScroll(event, on: display)
            window.emit(.pointerMoved(PhysicalPosition(x: Int32(clamping: Int64(event.event_x.rounded())),
                                                       y: Int32(clamping: Int64(event.event_y.rounded())))))
        case XI_ButtonPress, XI_ButtonRelease:
            let event = data.assumingMemoryBound(to: XIDeviceEvent.self).pointee
            guard event.flags & XIPointerEmulated == 0 else { return }
            if cookie.evtype == XI_ButtonRelease { fileDrop?.releaseButton(on: event.event, button: UInt32(clamping: event.detail), time: event.time) }
            guard let window = windows[event.event], tabletInput?.handle(event, on: window, window: { windows[$0] }) != true else { return }
            window.handleDeviceButton(event, pressed: cookie.evtype == XI_ButtonPress)
        case XI_RawMotion, XI_RawButtonPress, XI_RawButtonRelease, XI_RawKeyPress, XI_RawKeyRelease:
            guard let emit = deviceReceiver,
                  devicePolicy == .always || windows.values.contains(where: \.hasFocus) else { return }
            let event = data.assumingMemoryBound(to: XIRawEvent.self)
            let raw = event.pointee
            let id = DeviceID(UInt(clamping: raw.sourceid > 0 ? raw.sourceid : raw.deviceid))
            switch cookie.evtype {
            case XI_RawMotion:
                var x: Double = 0, y: Double = 0
                mado_x11_raw_motion(event, &x, &y)
                if x != 0 || y != 0 { emit(id, .mouseMotion(x: x, y: y)) }
                if supportsSmoothScroll {
                    var values = raw.valuators
                    values.values = raw.raw_values
                    let axes = loadScrollAxes(raw.sourceid > 0 ? raw.sourceid : raw.deviceid, on: display)
                    var horizontal = 0.0, vertical = 0.0
                    for axis in axes {
                        var amount = 0.0
                        guard mado_x11_has_valuator(&values, axis.number, &amount) != 0, amount.isFinite else { continue }
                        if axis.direction == XIScrollTypeHorizontal { horizontal += amount / axis.increment }
                        else { vertical -= amount / axis.increment }
                    }
                    if horizontal != 0 || vertical != 0 { emit(id, .mouseWheel(.lines(x: horizontal, y: vertical))) }
                }
            case XI_RawKeyPress, XI_RawKeyRelease:
                let key = UInt8(clamping: raw.detail)
                let symbol = XkbKeycodeToKeysym(display, key, 0, 0)
                emit(id, .key(scanCode: UInt32(key), virtualKey: UInt32(truncatingIfNeeded: symbol),
                              state: cookie.evtype == XI_RawKeyPress ? .pressed : .released))
            default:
                let pressed = cookie.evtype == XI_RawButtonPress
                guard raw.flags & XIPointerEmulated == 0 else { return }
                if let delta = x11Wheel(raw.detail) {
                    if pressed { emit(id, .mouseWheel(delta)) }
                } else {
                    emit(id, .button(x11Button(raw.detail), pressed ? .pressed : .released))
                }
            }
        default: break
        }
    }

    private func dispatchCrossing(_ event: XIEnterEvent, on display: OpaquePointer, entered: Bool) {
        guard event.mode == XINotifyNormal, event.detail != XINotifyInferior, let window = windows[event.event] else { return }
        let device = event.sourceid > 0 ? event.sourceid : event.deviceid
        if entered {
            guard tabletInput?.isTablet(device) != true else { return }
            _ = loadScrollAxes(device, on: display)
            window.emit(.pointerEntered(PhysicalPosition(x: Int32(clamping: Int64(event.event_x.rounded())),
                                                        y: Int32(clamping: Int64(event.event_y.rounded())))))
        } else if tabletInput?.leave(device, window: window) != true {
            window.emit(.pointerLeft)
        }
    }

    private func dispatchScroll(_ event: XIDeviceEvent, on display: OpaquePointer) {
        guard let window = windows[event.event], event.flags & XIPointerEmulated == 0 else { return }
        let device = event.sourceid > 0 ? event.sourceid : event.deviceid
        var axes = loadScrollAxes(device, on: display)
        guard !axes.isEmpty else { return }
        var values = event.valuators
        var x = 0.0, y = 0.0
        for index in axes.indices {
            var next = 0.0
            guard mado_x11_has_valuator(&values, axes[index].number, &next) != 0, next.isFinite else { continue }
            let delta = (axes[index].value - next) / axes[index].increment
            axes[index].value = next
            if axes[index].direction == XIScrollTypeHorizontal { x -= delta }
            else { y += delta }
        }
        scrollAxes[device] = axes
        if x != 0 || y != 0 { window.emitScroll(.lines(x: x, y: y), x: event.event_x, y: event.event_y) }
    }

    private func loadScrollAxes(_ device: Int32, on display: OpaquePointer) -> [MadoX11ScrollAxis] {
        if let axes = scrollAxes[device] { return axes }
        var axes = [MadoX11ScrollAxis](repeating: MadoX11ScrollAxis(), count: 16)
        let found = mado_x11_read_scroll_axes(display, device, &axes, Int32(axes.count))
        axes.removeLast(axes.count - Int(found))
        scrollAxes[device] = axes
        return axes
    }

    func takeWakeUp() -> Bool { wakeSignal.take() }

    func availableMonitors() -> [Monitor] {
        guard let connection else { return [] }
        return x11Monitors(connection)
    }

    func setClipboardText(_ text: String) throws { try openClipboard().setText(text) }
    func serverTime() throws(MadoError) -> Time { try openClipboard().serverTime() }

    func reserveMode(crtc: RRCrtc, for window: UInt) -> Bool {
        if let current = videoModesInUse[crtc] { return current == window }
        videoModesInUse[crtc] = window
        return true
    }

    func releaseMode(crtc: RRCrtc, for window: UInt) {
        if videoModesInUse[crtc] == window { videoModesInUse.removeValue(forKey: crtc) }
    }

    func readClipboardText(_ reply: @escaping LinuxTextReply) {
        do { try openClipboard().requestText(reply) }
        catch { reply(.failure(error)) }
    }

    func setSelectionItems(_ items: [String: Data], selection: LinuxSelection) throws {
        try openClipboard().setItems(items, selection: selection)
    }

    func requestSelectionFormats(_ selection: LinuxSelection, _ reply: @escaping LinuxFormatsReply) {
        do { try openClipboard().requestFormats(selection, reply) }
        catch { reply(.failure(error)) }
    }

    func requestSelectionData(_ mimeType: String, selection: LinuxSelection, _ reply: @escaping LinuxDataReply) {
        do { try openClipboard().requestData(mimeType, selection: selection, reply) }
        catch { reply(.failure(error)) }
    }

    func startDrag(window: any LinuxWindowControls, payload: LinuxDragPayload, actions: LinuxDragActions,
                   preferred: LinuxDragAction, icon: LinuxDragIcon?, _ reply: @escaping LinuxDragReply) throws {
        guard let fileDrop, let window = window as? X11Window else { throw MadoError.eventLoopInactive }
        try fileDrop.start(on: window, payload: payload, actions: actions, preferred: preferred, icon: icon,
                           clipboard: openClipboard(), reply: reply)
    }

    func cancelDrag() { fileDrop?.cancel() }

    func requestDragData(_ id: UUID, mime: String, _ reply: @escaping LinuxDataReply) {
        guard let fileDrop else { reply(.success(nil)); return }
        do { try fileDrop.requestDragData(id, mime: mime, clipboard: openClipboard(), reply) }
        catch { reply(.failure(error)) }
    }

    private func openClipboard() throws(MadoError) -> X11Clipboard {
        if let clipboard { return clipboard }
        guard let connection else { throw .eventLoopInactive }
        let clipboard = try X11Clipboard(display: connection)
        self.clipboard = clipboard
        return clipboard
    }

    func makeWindow(
        _ attributes: WindowAttributes, parent: (any LinuxWindowControls)?,
        events: @escaping (WindowEvent) -> Void
    ) throws -> any LinuxWindowControls & NativeWindow {
        guard parent == nil, attributes.linux.waylandRole == nil else {
            throw MadoError.operationUnavailable("Wayland window role on X11")
        }
        guard let connection else { throw MadoError.eventLoopInactive }
        let window = try X11Window(owner: self, display: connection, attributes: attributes, events: events)
        fileDrop?.register(window.id)
        windows[window.id] = window
        XFlush(connection)
        return window
    }

    func atom(_ name: String, on display: OpaquePointer) -> Atom {
        if let atom = atoms[name] { return atom }
        let atom = XInternAtom(display, name, 0)
        atoms[name] = atom
        return atom
    }

    func removeWindow(_ id: UInt) {
        fileDrop?.forget(id)
        tabletInput?.forgetWindow(id)
        clipboard?.cancelDrop(on: id)
        windows.removeValue(forKey: id)
    }
}

extension X11EventLoop: NativeEventLoop {}

func x11Error(_ operation: String) -> MadoError {
    .systemCall(operation, code: UInt32(bitPattern: errno))
}

func x11Wheel(_ button: Int32) -> MouseScrollDelta? {
    switch button {
    case 4: .lines(x: 0, y: 1)
    case 5: .lines(x: 0, y: -1)
    case 6: .lines(x: -1, y: 0)
    case 7: .lines(x: 1, y: 0)
    default: nil
    }
}

func x11Button(_ button: Int32) -> MouseButton {
    switch button {
    case 1: .left
    case 2: .middle
    case 3: .right
    case 8: .back
    case 9: .forward
    default: .other(UInt16(clamping: button))
    }
}
#endif
