#if os(Linux)
import CWayland

final class WaylandGestures {
    enum Kind: Hashable { case swipe, pinch, hold }
    private struct Gesture {
        let surface: OpaquePointer
        let fingers: UInt32
        var scale: Double = 1
    }

    private unowned let owner: WaylandEventLoop
    private let swipe: OpaquePointer?
    private let pinch: OpaquePointer?
    private let hold: OpaquePointer?
    private var active: [Kind: Gesture] = [:]

    init(owner: WaylandEventLoop, manager: OpaquePointer, pointer: OpaquePointer) {
        self.owner = owner
        swipe = zwp_pointer_gestures_v1_get_swipe_gesture(manager, pointer)
        pinch = zwp_pointer_gestures_v1_get_pinch_gesture(manager, pointer)
        hold = wl_proxy_get_version(manager) >= 3 ? zwp_pointer_gestures_v1_get_hold_gesture(manager, pointer) : nil
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let swipe { zwp_pointer_gesture_swipe_v1_add_listener(swipe, swipeListener, context) }
        if let pinch { zwp_pointer_gesture_pinch_v1_add_listener(pinch, pinchListener, context) }
        if let hold { zwp_pointer_gesture_hold_v1_add_listener(hold, holdListener, context) }
    }

    func destroy() {
        for kind in Array(active.keys) { end(kind, phase: .cancelled) }
        if let swipe { zwp_pointer_gesture_swipe_v1_destroy(swipe) }
        if let pinch { zwp_pointer_gesture_pinch_v1_destroy(pinch) }
        if let hold { zwp_pointer_gesture_hold_v1_destroy(hold) }
    }

    func forgetWindow(_ surface: OpaquePointer) { active = active.filter { $0.value.surface != surface } }

    func begin(_ kind: Kind, surface: OpaquePointer?, fingers: UInt32) {
        guard let surface, let window = owner.window(surface) else { return }
        end(kind, phase: .cancelled)
        active[kind] = Gesture(surface: surface, fingers: fingers)
        emit(window, kind: kind, fingers: fingers, phase: .started)
    }

    func update(_ kind: Kind, dx: Int32, dy: Int32, scale: Int32 = 256, rotation: Int32 = 0) {
        guard var gesture = active[kind], let window = owner.window(gesture.surface) else { return }
        let next = Double(scale) / 256
        let delta = next - gesture.scale
        gesture.scale = next
        active[kind] = gesture
        emit(window, kind: kind, fingers: gesture.fingers, phase: .moved, x: Double(dx) * window.scaleFactor / 256,
             y: Double(dy) * window.scaleFactor / 256, pinch: delta, rotation: -Double(rotation) / 256)
    }

    func end(_ kind: Kind, phase: TouchPhase) {
        guard let gesture = active.removeValue(forKey: kind), let window = owner.window(gesture.surface) else { return }
        emit(window, kind: kind, fingers: gesture.fingers, phase: phase)
    }

    private func emit(_ window: WaylandWindow, kind: Kind, fingers: UInt32, phase: TouchPhase,
                      x: Double = 0, y: Double = 0, pinch: Double = 0, rotation: Double = 0) {
        if kind == .hold {
            window.emit(.holdGesture(fingers: fingers, phase: phase))
        } else {
            window.emit(.panGesture(x: x, y: y, phase: phase))
            if kind == .pinch {
                window.emit(.pinchGesture(delta: pinch, phase: phase))
                window.emit(.rotationGesture(delta: rotation, phase: phase))
            }
        }
    }
}

private func withGestures(_ context: UnsafeMutableRawPointer?, _ action: (WaylandGestures) -> Void) {
    guard let context else { return }
    let gestures = Unmanaged<WaylandGestures>.fromOpaque(context).takeUnretainedValue()
    action(gestures)
}

nonisolated(unsafe) private let swipeListener = waylandListener(zwp_pointer_gesture_swipe_v1_listener(
    begin: { context, _, _, _, surface, fingers in
        let value = surface.map { UInt(bitPattern: $0) } ?? 0
        withGestures(context) { $0.begin(.swipe, surface: OpaquePointer(bitPattern: value), fingers: fingers) }
    },
    update: { context, _, _, dx, dy in withGestures(context) { $0.update(.swipe, dx: dx, dy: dy) } },
    end: { context, _, _, _, cancelled in withGestures(context) { $0.end(.swipe, phase: cancelled == 0 ? .ended : .cancelled) } }
))

nonisolated(unsafe) private let pinchListener = waylandListener(zwp_pointer_gesture_pinch_v1_listener(
    begin: { context, _, _, _, surface, fingers in
        let value = surface.map { UInt(bitPattern: $0) } ?? 0
        withGestures(context) { $0.begin(.pinch, surface: OpaquePointer(bitPattern: value), fingers: fingers) }
    },
    update: { context, _, _, dx, dy, scale, rotation in
        withGestures(context) { $0.update(.pinch, dx: dx, dy: dy, scale: scale, rotation: rotation) }
    },
    end: { context, _, _, _, cancelled in withGestures(context) { $0.end(.pinch, phase: cancelled == 0 ? .ended : .cancelled) } }
))

nonisolated(unsafe) private let holdListener = waylandListener(zwp_pointer_gesture_hold_v1_listener(
    begin: { context, _, _, _, surface, fingers in
        let value = surface.map { UInt(bitPattern: $0) } ?? 0
        withGestures(context) { $0.begin(.hold, surface: OpaquePointer(bitPattern: value), fingers: fingers) }
    },
    end: { context, _, _, _, cancelled in withGestures(context) { $0.end(.hold, phase: cancelled == 0 ? .ended : .cancelled) } }
))
#endif
