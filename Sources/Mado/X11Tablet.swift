#if os(Linux)
import CX11

final class X11TabletInput {
    private enum AxisKind: String, CaseIterable {
        case pressure = "Abs Pressure"
        case distance = "Abs Distance"
        case tiltX = "Abs Tilt X"
        case tiltY = "Abs Tilt Y"
        case rotation = "Abs Rotary Z"
        case wheel = "Abs Wheel"
        case throttle = "Abs Throttle"
        case stripX = "Abs Rotary X"
        case stripY = "Abs Rotary Y"
        case dial = "Rel Dial"
    }

    private struct Axis {
        let number: Int32
        let min: Double
        let max: Double

        func normalized(_ value: Double) -> Double {
            guard max > min else { return 0 }
            return Swift.max(0, Swift.min(1, (value - min) / (max - min)))
        }
    }

    private enum DeviceKind {
        case tool(TabletToolKind)
        case pad
        case other
    }

    private struct Device {
        let kind: DeviceKind
        let axes: [AxisKind: Axis]
        var values: [AxisKind: Double] = [:]
        var buttons: Set<UInt32> = []
        var window: UInt?
        var position = PhysicalPosition(x: 0, y: 0)
    }

    private let display: OpaquePointer
    private let labels: [Atom: AxisKind]
    private var devices: [Int32: Device] = [:]

    init(display: OpaquePointer) {
        self.display = display
        labels = Dictionary(uniqueKeysWithValues: AxisKind.allCases.map { (XInternAtom(display, $0.rawValue, 0), $0) })
    }

    func isTablet(_ source: Int32) -> Bool {
        switch device(source).kind {
        case .tool, .pad: true
        case .other: false
        }
    }

    private func device(_ source: Int32) -> Device {
        if let device = devices[source] { return device }
        let result = queryDevice(source)
        devices[source] = result
        return result
    }

    private func queryDevice(_ source: Int32) -> Device {
        var count: Int32 = 0
        guard let list = XIQueryDevice(display, XIAllDevices, &count) else { return Device(kind: .other, axes: [:]) }
        defer { XIFreeDeviceInfo(list) }
        guard let info = UnsafeBufferPointer(start: list, count: Int(count)).first(where: { $0.deviceid == source }) else {
            return Device(kind: .other, axes: [:])
        }
        let classes = UnsafeBufferPointer(start: info.classes, count: Int(info.num_classes))
        if classes.contains(where: { $0?.pointee.type == XITouchClass }) {
            return Device(kind: .other, axes: [:])
        }
        var axes: [AxisKind: Axis] = [:]
        for descriptor in classes {
            guard let descriptor, descriptor.pointee.type == XIValuatorClass else { continue }
            let native = UnsafeRawPointer(descriptor).assumingMemoryBound(to: XIValuatorClassInfo.self).pointee
            if let label = labels[native.label] {
                axes[label] = Axis(number: native.number, min: native.min, max: native.max)
            }
        }
        let name = info.name.map { String(cString: $0).lowercased() } ?? ""
        let words = name.split { !$0.isLetter }
        if words.contains("pad") && (words.contains("wacom") || words.contains("tablet") || axes[.stripX] != nil || axes[.stripY] != nil) {
            return Device(kind: .pad, axes: axes)
        }
        // Absolute X/Y alone also identify virtual mice, which must keep ordinary pointer events.
        guard axes[.pressure] != nil || axes[.tiltX] != nil || axes[.tiltY] != nil else {
            return Device(kind: .other, axes: [:])
        }
        let kind: TabletToolKind = if words.contains("eraser") || words.contains("rubber") { .eraser }
            else if words.contains("airbrush") { .airbrush }
            else if words.contains("brush") { .brush }
            else if words.contains("pencil") { .pencil }
            else if words.contains("lens") { .lens }
            else { .pen }
        return Device(kind: .tool(kind), axes: axes)
    }

    func forgetWindow(_ window: UInt) {
        for source in Array(devices.keys) where devices[source]?.window == window { devices[source]?.window = nil }
    }

    func updateDevice(_ id: Int32) {
        // A new descriptor may have different axes, but an active tool keeps its focus and buttons.
        guard let previous = devices[id] else { return }
        var next = queryDevice(id)
        next.window = previous.window
        next.position = previous.position
        next.buttons = previous.buttons
        devices[id] = next
    }

    func removeDevice(_ id: Int32, window: (UInt) -> X11Window?) {
        guard let device = devices.removeValue(forKey: id), let focus = device.window, let window = window(focus) else { return }
        switch device.kind {
        case .tool(let kind): emitTool(device, id: UInt32(clamping: id), kind: kind, phase: .canceled, window: window)
        case .pad: window.emit(.tabletPad(TabletPadEvent(id: UInt32(clamping: id), input: .removed)))
        case .other: break
        }
    }

    func leave(_ source: Int32, window: X11Window) -> Bool {
        var device = device(source)
        let id = UInt32(clamping: source)
        switch device.kind {
        case .tool(let kind):
            if device.window == window.id { emitTool(device, id: id, kind: kind, phase: .left, window: window) }
        case .pad:
            if device.window == window.id { window.emit(.tabletPad(TabletPadEvent(id: id, input: .left))) }
        case .other: return false
        }
        if device.window == window.id {
            device.window = nil
            device.values.removeAll()
            device.buttons.removeAll()
            devices[source] = device
        }
        return true
    }

    func handle(_ event: XIDeviceEvent, on current: X11Window, window: (UInt) -> X11Window?) -> Bool {
        let source = event.sourceid > 0 ? event.sourceid : event.deviceid
        var device = device(source)
        if case .other = device.kind { return false }
        let id = UInt32(clamping: source)
        if let old = device.window, old != current.id, let previous = window(old) { _ = leave(source, window: previous) }
        let entered = device.window != current.id
        if entered {
            device.window = current.id
            device.values.removeAll()
            device.buttons.removeAll()
        }
        device.position = PhysicalPosition(x: Int32(clamping: Int64(event.event_x.rounded())),
                                           y: Int32(clamping: Int64(event.event_y.rounded())))
        var native = event.valuators
        var updated: Set<AxisKind> = []
        for (type, axis) in device.axes {
            var value = 0.0
            if mado_x11_has_valuator(&native, axis.number, &value) != 0, value.isFinite {
                device.values[type] = value
                updated.insert(type)
            }
        }
        switch device.kind {
        case .tool(let kind):
            if entered { emitTool(device, id: id, kind: kind, phase: .entered, window: current) }
            if event.evtype == XI_Motion {
                emitTool(device, id: id, kind: kind, phase: .moved, window: current)
            } else {
                let pressed = event.evtype == XI_ButtonPress
                let detail = UInt32(clamping: event.detail)
                let button: TabletToolButton = switch detail {
                case 1: .contact
                case 2: .primary
                case 3: .secondary
                case 8: .tertiary
                default: .other(detail)
                }
                if button == .contact { emitTool(device, id: id, kind: kind, phase: pressed ? .pressed : .released, window: current) }
                else {
                    if pressed { device.buttons.insert(detail) } else { device.buttons.remove(detail) }
                    emitTool(device, id: id, kind: kind, phase: .moved, window: current)
                }
                current.emit(.tabletToolButton(id: id, button: button, state: pressed ? .pressed : .released))
            }
        case .pad:
            if entered { current.emit(.tabletPad(TabletPadEvent(id: id, input: .entered(tabletID: nil)))) }
            if event.evtype != XI_Motion {
                let state: ElementState = event.evtype == XI_ButtonPress ? .pressed : .released
                current.emit(.tabletPad(TabletPadEvent(id: id, input: .button(index: UInt32(clamping: event.detail - 1), state: state))))
            }
            for kind in updated {
                guard let axis = device.axes[kind], let value = device.values[kind] else { continue }
                let input: TabletPadEvent.Input? = switch kind {
                case .wheel, .rotation: .ring(index: kind == .wheel ? 0 : 1, angle: axis.normalized(value) * 360, finger: false)
                case .stripX, .stripY: .strip(index: kind == .stripX ? 0 : 1, position: axis.normalized(value), finger: false)
                case .dial: .dial(index: 0, delta: value)
                default: nil
                }
                if let input { current.emit(.tabletPad(TabletPadEvent(id: id, input: input))) }
            }
        case .other: break
        }
        devices[source] = device
        return true
    }

    private func emitTool(_ device: Device, id: UInt32, kind: TabletToolKind, phase: PenPhase, window: X11Window) {
        func normalized(_ type: AxisKind) -> Double? {
            guard let axis = device.axes[type], let value = device.values[type] else { return nil }
            return axis.normalized(value)
        }
        func tilt(_ type: AxisKind) -> Int32? {
            device.values[type].map { Int32(max(-90, min(90, $0))) }
        }
        let rotation = normalized(.rotation).map { $0 * 359 }
        let barrel = normalized(.throttle) ?? (kind == .airbrush ? normalized(.wheel) : nil)
        let details = TabletToolDetails(kind: kind, tabletID: nil, serial: nil, hardwareID: nil,
                                        distance: normalized(.distance), tangentialPressure: barrel.map { $0 * 2 - 1 },
                                        rotationDegrees: rotation)
        window.emit(.pen(PenEvent(id: id, phase: phase, position: device.position, pressure: normalized(.pressure),
                                  tiltX: tilt(.tiltX), tiltY: tilt(.tiltY), rotation: rotation.map { UInt32($0) },
                                  barrelButton: !device.buttons.isEmpty, eraser: kind == .eraser, details: details)))
    }
}
#endif
