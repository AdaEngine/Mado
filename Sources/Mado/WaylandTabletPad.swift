#if os(Linux)
import CWayland

final class WaylandTabletPad {
    private unowned let owner: WaylandEventLoop
    unowned let seat: WaylandTabletSeat
    let handle: OpaquePointer
    private let id: UInt32
    private var surface: OpaquePointer?
    private var groups: [WaylandPadGroup] = []
    private var nextAxis: [WaylandPadAxis.Kind: UInt32] = [:]

    init(owner: WaylandEventLoop, seat: WaylandTabletSeat, handle: OpaquePointer, id: UInt32) {
        self.owner = owner
        self.seat = seat
        self.handle = handle
        self.id = id
        zwp_tablet_pad_v2_add_listener(handle, padListener, Unmanaged.passUnretained(self).toOpaque())
    }

    func addGroup(_ group: OpaquePointer) {
        groups.append(WaylandPadGroup(pad: self, handle: group, index: UInt32(groups.count)))
    }

    fileprivate func axisIndex(_ kind: WaylandPadAxis.Kind) -> UInt32 {
        let index = nextAxis[kind, default: 0]
        nextAxis[kind] = index + 1
        return index
    }

    func enter(surface: OpaquePointer?, tablet: OpaquePointer?) {
        self.surface = surface
        emit(.entered(tabletID: seat.tabletID(tablet)))
    }

    func leave(_ surface: OpaquePointer?) {
        guard self.surface == surface else { return }
        emit(.left)
        self.surface = nil
        for group in groups { group.reset() }
    }

    func forgetWindow(_ handle: OpaquePointer) {
        if surface == handle {
            surface = nil
            for group in groups { group.reset() }
        }
    }

    func emit(_ input: TabletPadEvent.Input) { owner.window(surface)?.emit(.tabletPad(TabletPadEvent(id: id, input: input))) }

    func destroy() {
        emit(.removed)
        for group in groups { group.destroy() }
        groups.removeAll()
        zwp_tablet_pad_v2_destroy(handle)
    }
}

private final class WaylandPadGroup {
    private unowned let pad: WaylandTabletPad
    private let handle: OpaquePointer
    private let index: UInt32
    private var axes: [WaylandPadAxis] = []

    init(pad: WaylandTabletPad, handle: OpaquePointer, index: UInt32) {
        self.pad = pad
        self.handle = handle
        self.index = index
        zwp_tablet_pad_group_v2_add_listener(handle, groupListener, Unmanaged.passUnretained(self).toOpaque())
    }

    func addAxis(_ axis: OpaquePointer, kind: WaylandPadAxis.Kind) {
        axes.append(WaylandPadAxis(pad: pad, handle: axis, kind: kind, index: pad.axisIndex(kind)))
    }

    func switchMode(_ mode: UInt32) { pad.emit(.mode(group: index, mode: mode)) }
    func reset() { for axis in axes { axis.reset() } }

    func destroy() {
        for axis in axes { axis.destroy() }
        axes.removeAll()
        zwp_tablet_pad_group_v2_destroy(handle)
    }
}

private final class WaylandPadAxis {
    enum Kind { case ring, strip, dial }
    private unowned let pad: WaylandTabletPad
    private let handle: OpaquePointer
    private let kind: Kind
    private let index: UInt32
    var finger = false
    var value: Double?
    var stopped = false

    init(pad: WaylandTabletPad, handle: OpaquePointer, kind: Kind, index: UInt32) {
        self.pad = pad
        self.handle = handle
        self.kind = kind
        self.index = index
        let data = Unmanaged.passUnretained(self).toOpaque()
        switch kind {
        case .ring: zwp_tablet_pad_ring_v2_add_listener(handle, ringListener, data)
        case .strip: zwp_tablet_pad_strip_v2_add_listener(handle, stripListener, data)
        case .dial: zwp_tablet_pad_dial_v2_add_listener(handle, dialListener, data)
        }
    }

    func frame() {
        switch kind {
        case .ring:
            if let value { pad.emit(.ring(index: index, angle: value, finger: finger)) }
            if stopped { pad.emit(.ring(index: index, angle: nil, finger: finger)) }
        case .strip:
            if let value { pad.emit(.strip(index: index, position: value, finger: finger)) }
            if stopped { pad.emit(.strip(index: index, position: nil, finger: finger)) }
        case .dial:
            if let value, value != 0 { pad.emit(.dial(index: index, delta: value)) }
        }
        if stopped { reset() }
        else { value = nil }
    }

    func reset() { finger = false; value = nil; stopped = false }

    func destroy() {
        switch kind {
        case .ring: zwp_tablet_pad_ring_v2_destroy(handle)
        case .strip: zwp_tablet_pad_strip_v2_destroy(handle)
        case .dial: zwp_tablet_pad_dial_v2_destroy(handle)
        }
    }
}

nonisolated(unsafe) private let padListener = waylandListener(zwp_tablet_pad_v2_listener(
    group: { data, _, group in if let group { withTablet(data, WaylandTabletPad.self) { $0.addGroup(group) } } },
    path: { _, _, _ in },
    buttons: { _, _, _ in },
    done: { _, _ in },
    button: { data, _, _, button, state in
        let pressed = state == UInt32(ZWP_TABLET_PAD_V2_BUTTON_STATE_PRESSED.rawValue)
        withTablet(data, WaylandTabletPad.self) { $0.emit(.button(index: button, state: pressed ? .pressed : .released)) }
    },
    enter: { data, _, _, tablet, surface in withTablet(data, WaylandTabletPad.self) { $0.enter(surface: surface, tablet: tablet) } },
    leave: { data, _, _, surface in withTablet(data, WaylandTabletPad.self) { $0.leave(surface) } },
    removed: { data, _ in withTablet(data, WaylandTabletPad.self) { $0.seat.removePad($0.handle) } }
))

nonisolated(unsafe) private let groupListener = waylandListener(zwp_tablet_pad_group_v2_listener(
    buttons: { _, _, _ in },
    ring: { data, _, ring in if let ring { withTablet(data, WaylandPadGroup.self) { $0.addAxis(ring, kind: .ring) } } },
    strip: { data, _, strip in if let strip { withTablet(data, WaylandPadGroup.self) { $0.addAxis(strip, kind: .strip) } } },
    modes: { _, _, _ in },
    done: { _, _ in },
    mode_switch: { data, _, _, _, mode in withTablet(data, WaylandPadGroup.self) { $0.switchMode(mode) } },
    dial: { data, _, dial in if let dial { withTablet(data, WaylandPadGroup.self) { $0.addAxis(dial, kind: .dial) } } }
))

nonisolated(unsafe) private let ringListener = waylandListener(zwp_tablet_pad_ring_v2_listener(
    source: { data, _, source in
        withTablet(data, WaylandPadAxis.self) { $0.finger = source == UInt32(ZWP_TABLET_PAD_RING_V2_SOURCE_FINGER.rawValue) }
    },
    angle: { data, _, angle in withTablet(data, WaylandPadAxis.self) { $0.value = Double(angle) / 256 } },
    stop: { data, _ in withTablet(data, WaylandPadAxis.self) { $0.stopped = true } },
    frame: { data, _, _ in withTablet(data, WaylandPadAxis.self) { $0.frame() } }
))

nonisolated(unsafe) private let stripListener = waylandListener(zwp_tablet_pad_strip_v2_listener(
    source: { data, _, source in
        withTablet(data, WaylandPadAxis.self) { $0.finger = source == UInt32(ZWP_TABLET_PAD_STRIP_V2_SOURCE_FINGER.rawValue) }
    },
    position: { data, _, position in withTablet(data, WaylandPadAxis.self) { $0.value = Double(min(position, 65535)) / 65535 } },
    stop: { data, _ in withTablet(data, WaylandPadAxis.self) { $0.stopped = true } },
    frame: { data, _, _ in withTablet(data, WaylandPadAxis.self) { $0.frame() } }
))

nonisolated(unsafe) private let dialListener = waylandListener(zwp_tablet_pad_dial_v2_listener(
    delta: { data, _, value in withTablet(data, WaylandPadAxis.self) { $0.value = ($0.value ?? 0) + Double(value) / 120 } },
    frame: { data, _, _ in withTablet(data, WaylandPadAxis.self) { $0.frame() } }
))
#endif
