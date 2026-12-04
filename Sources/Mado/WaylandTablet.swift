#if os(Linux)
import CWayland

final class WaylandTabletSeat {
    private unowned let owner: WaylandEventLoop
    private let handle: OpaquePointer
    private var tablets: [OpaquePointer: UInt32] = [:]
    private var tools: [OpaquePointer: WaylandTabletTool] = [:]
    private var pads: [OpaquePointer: WaylandTabletPad] = [:]
    private var nextID: UInt32 = 0

    init?(owner: WaylandEventLoop, manager: OpaquePointer, seat: OpaquePointer) {
        guard let handle = zwp_tablet_manager_v2_get_tablet_seat(manager, seat) else { return nil }
        self.owner = owner
        self.handle = handle
        zwp_tablet_seat_v2_add_listener(handle, tabletSeatListener, Unmanaged.passUnretained(self).toOpaque())
    }

    func addTablet(_ tablet: OpaquePointer) {
        tablets[tablet] = allocateID()
        zwp_tablet_v2_add_listener(tablet, tabletListener, Unmanaged.passUnretained(self).toOpaque())
    }

    func removeTablet(_ tablet: OpaquePointer) {
        if tablets.removeValue(forKey: tablet) != nil { zwp_tablet_v2_destroy(tablet) }
    }

    func addTool(_ tool: OpaquePointer) {
        tools[tool] = WaylandTabletTool(owner: owner, seat: self, handle: tool, id: allocateID())
    }

    func removeTool(_ tool: OpaquePointer) {
        tools.removeValue(forKey: tool)?.destroy()
    }

    func addPad(_ pad: OpaquePointer) { pads[pad] = WaylandTabletPad(owner: owner, seat: self, handle: pad, id: allocateID()) }
    func removePad(_ pad: OpaquePointer) { pads.removeValue(forKey: pad)?.destroy() }
    func tabletID(_ tablet: OpaquePointer?) -> UInt32? { tablet.flatMap { tablets[$0] } }

    private func allocateID() -> UInt32 {
        nextID &+= 1
        return nextID
    }

    func forgetWindow(_ surface: OpaquePointer) {
        for tool in tools.values { tool.forgetWindow(surface) }
        for pad in pads.values { pad.forgetWindow(surface) }
    }

    func destroy() {
        for tool in tools.values { tool.destroy() }
        tools.removeAll()
        for pad in pads.values { pad.destroy() }
        pads.removeAll()
        for tablet in tablets.keys { zwp_tablet_v2_destroy(tablet) }
        tablets.removeAll()
        zwp_tablet_seat_v2_destroy(handle)
    }
}

private final class WaylandTabletTool {
    private unowned let owner: WaylandEventLoop
    unowned let seat: WaylandTabletSeat
    let handle: OpaquePointer
    private let id: UInt32
    private var tabletID: UInt32?
    private var surface: OpaquePointer?
    private var position: (x: Int32, y: Int32) = (0, 0)
    private var buttons: Set<UInt32> = []
    private enum Change {
        case phase(PenPhase)
        case button(TabletToolButton, ElementState)
        case wheel(Double, Int32)
    }
    private var pending: [Change] = []
    private var changed = false
    var pressure: Double?
    var tiltX: Int32?
    var tiltY: Int32?
    var rotation: Double?
    var distance: Double?
    var tangentialPressure: Double?
    var serial: UInt64?
    var hardwareID: UInt64?
    var kind: TabletToolKind = .unknown

    init(owner: WaylandEventLoop, seat: WaylandTabletSeat, handle: OpaquePointer, id: UInt32) {
        self.owner = owner
        self.seat = seat
        self.handle = handle
        self.id = id
        zwp_tablet_tool_v2_add_listener(handle, toolListener, Unmanaged.passUnretained(self).toOpaque())
    }

    func destroy() {
        if let window = owner.window(surface) { emit(.canceled, to: window) }
        zwp_tablet_tool_v2_destroy(handle)
    }

    func forgetWindow(_ surface: OpaquePointer) {
        if self.surface == surface { clear() }
    }

    func enter(_ surface: OpaquePointer?, tablet: OpaquePointer?) {
        clear()
        self.surface = surface
        tabletID = seat.tabletID(tablet)
        pending.append(.phase(.entered))
    }

    func transition(_ phase: PenPhase) { pending.append(.phase(phase)) }
    func axisChanged() { changed = true }

    func move(_ x: Int32, _ y: Int32) {
        position = (x, y)
        changed = true
    }

    func button(_ code: UInt32, pressed: Bool) {
        if pressed { buttons.insert(code) } else { buttons.remove(code) }
        let button: TabletToolButton = switch code {
        case 0x14b: .primary
        case 0x14c: .secondary
        case 0x149: .tertiary
        default: .other(code)
        }
        pending.append(.button(button, pressed ? .pressed : .released))
        changed = true
    }

    func contact(_ pressed: Bool) {
        pending.append(.phase(pressed ? .pressed : .released))
        pending.append(.button(.contact, pressed ? .pressed : .released))
    }

    func wheel(degrees: Int32, clicks: Int32) { pending.append(.wheel(Double(degrees) / 256, clicks)) }

    func frame() {
        var left = false
        if let window = owner.window(surface) {
            if changed && !pending.contains(where: { if case .phase = $0 { return true }; return false }) {
                emit(.moved, to: window)
            }
            for change in pending {
                switch change {
                case .phase(let phase):
                    emit(phase, to: window)
                    if phase == .left { left = true }
                case .button(let button, let state): window.emit(.tabletToolButton(id: id, button: button, state: state))
                case .wheel(let degrees, let clicks): window.emit(.tabletToolWheel(id: id, degrees: degrees, clicks: clicks))
                }
            }
        }
        if left { clear() }
        pending.removeAll(keepingCapacity: true)
        changed = false
    }

    private func clear() {
        surface = nil
        tabletID = nil
        position = (0, 0)
        pressure = nil
        tiltX = nil
        tiltY = nil
        rotation = nil
        distance = nil
        tangentialPressure = nil
        buttons.removeAll()
        pending.removeAll()
        changed = false
    }

    private func emit(_ phase: PenPhase, to window: WaylandWindow) {
        let point = PhysicalPosition(x: Int32(clamping: Int64((Double(position.x) * window.scaleFactor / 256).rounded())),
                                     y: Int32(clamping: Int64((Double(position.y) * window.scaleFactor / 256).rounded())))
        let details = TabletToolDetails(kind: kind, tabletID: tabletID, serial: serial, hardwareID: hardwareID,
                                        distance: distance, tangentialPressure: tangentialPressure, rotationDegrees: rotation)
        window.emit(.pen(PenEvent(id: id, phase: phase, position: point, pressure: pressure, tiltX: tiltX, tiltY: tiltY,
                                  rotation: rotation.map { UInt32(clamping: Int($0)) }, barrelButton: !buttons.isEmpty,
                                  eraser: kind == .eraser, details: details)))
    }
}

func withTablet<T: AnyObject>(_ context: UnsafeMutableRawPointer?, _ type: T.Type,
                                      _ action: (T) -> Void) {
    guard let context else { return }
    let object = Unmanaged<T>.fromOpaque(context).takeUnretainedValue()
    action(object)
}

nonisolated(unsafe) private let tabletSeatListener = waylandListener(zwp_tablet_seat_v2_listener(
    tablet_added: { context, _, tablet in
        guard let tablet else { return }
        let value = UInt(bitPattern: tablet)
        withTablet(context, WaylandTabletSeat.self) { $0.addTablet(OpaquePointer(bitPattern: value)!) }
    },
    tool_added: { context, _, tool in
        guard let tool else { return }
        let value = UInt(bitPattern: tool)
        withTablet(context, WaylandTabletSeat.self) { $0.addTool(OpaquePointer(bitPattern: value)!) }
    },
    pad_added: { context, _, pad in
        guard let pad else { return }
        withTablet(context, WaylandTabletSeat.self) { $0.addPad(pad) }
    }
))

nonisolated(unsafe) private let tabletListener = {
    var listener = zwp_tablet_v2_listener()
    listener.name = { _, _, _ in }
    listener.id = { _, _, _, _ in }
    listener.path = { _, _, _ in }
    listener.done = { _, _ in }
    listener.removed = { context, tablet in
        guard let tablet else { return }
        let value = UInt(bitPattern: tablet)
        withTablet(context, WaylandTabletSeat.self) { $0.removeTablet(OpaquePointer(bitPattern: value)!) }
    }
    listener.bustype = { _, _, _ in }
    return waylandListener(listener)
}()

nonisolated(unsafe) private let toolListener = waylandListener(zwp_tablet_tool_v2_listener(
    type: { context, _, type in
        let kind: TabletToolKind = switch zwp_tablet_tool_v2_type(rawValue: type) {
        case ZWP_TABLET_TOOL_V2_TYPE_PEN: .pen
        case ZWP_TABLET_TOOL_V2_TYPE_ERASER: .eraser
        case ZWP_TABLET_TOOL_V2_TYPE_BRUSH: .brush
        case ZWP_TABLET_TOOL_V2_TYPE_PENCIL: .pencil
        case ZWP_TABLET_TOOL_V2_TYPE_AIRBRUSH: .airbrush
        case ZWP_TABLET_TOOL_V2_TYPE_FINGER: .finger
        case ZWP_TABLET_TOOL_V2_TYPE_MOUSE: .mouse
        case ZWP_TABLET_TOOL_V2_TYPE_LENS: .lens
        default: .unknown
        }
        withTablet(context, WaylandTabletTool.self) { $0.kind = kind }
    },
    hardware_serial: { context, _, high, low in
        withTablet(context, WaylandTabletTool.self) { $0.serial = UInt64(high) << 32 | UInt64(low) }
    },
    hardware_id_wacom: { context, _, high, low in
        withTablet(context, WaylandTabletTool.self) { $0.hardwareID = UInt64(high) << 32 | UInt64(low) }
    },
    capability: { _, _, _ in },
    done: { _, _ in },
    removed: { context, _ in withTablet(context, WaylandTabletTool.self) { $0.seat.removeTool($0.handle) } },
    proximity_in: { context, _, _, tablet, surface in
        withTablet(context, WaylandTabletTool.self) { $0.enter(surface, tablet: tablet) }
    },
    proximity_out: { context, _ in withTablet(context, WaylandTabletTool.self) { $0.transition(.left) } },
    down: { context, _, _ in withTablet(context, WaylandTabletTool.self) { $0.contact(true) } },
    up: { context, _ in withTablet(context, WaylandTabletTool.self) { $0.contact(false) } },
    motion: { context, _, x, y in withTablet(context, WaylandTabletTool.self) { $0.move(x, y) } },
    pressure: { context, _, pressure in
        withTablet(context, WaylandTabletTool.self) { $0.pressure = Double(min(pressure, 65535)) / 65535; $0.axisChanged() }
    },
    distance: { context, _, distance in
        withTablet(context, WaylandTabletTool.self) { $0.distance = Double(min(distance, 65535)) / 65535; $0.axisChanged() }
    },
    tilt: { context, _, x, y in
        withTablet(context, WaylandTabletTool.self) { $0.tiltX = x / 256; $0.tiltY = y / 256; $0.axisChanged() }
    },
    rotation: { context, _, degrees in
        withTablet(context, WaylandTabletTool.self) {
            $0.rotation = (Double(degrees) / 256 + 360).truncatingRemainder(dividingBy: 360)
            $0.axisChanged()
        }
    },
    slider: { context, _, position in
        withTablet(context, WaylandTabletTool.self) {
            $0.tangentialPressure = Double(max(-65535, min(65535, position))) / 65535
            $0.axisChanged()
        }
    },
    wheel: { context, _, degrees, clicks in
        withTablet(context, WaylandTabletTool.self) { $0.wheel(degrees: degrees, clicks: clicks) }
    },
    button: { context, _, _, code, state in
        withTablet(context, WaylandTabletTool.self) { $0.button(code, pressed: state == UInt32(ZWP_TABLET_TOOL_V2_BUTTON_STATE_PRESSED.rawValue)) }
    },
    frame: { context, _, _ in withTablet(context, WaylandTabletTool.self) { $0.frame() } }
))
#endif
