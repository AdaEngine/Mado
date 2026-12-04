#if os(Linux)
import CWayland

final class WaylandFrame {
    enum Side: CaseIterable { case top, left, right, bottom }
    enum Action { case close, maximize, minimize, move, resize(ResizeDirection) }

    struct Insets: Equatable {
        var top: Int32 = 0
        var border: Int32 = 0
        var x: Int32 { 2 * border }
        var y: Int32 { top + border }
    }

    private struct Part {
        let surface: OpaquePointer
        let role: OpaquePointer
        let side: Side
    }

    private struct Appearance: Equatable {
        let width: Int32
        let height: Int32
        let insets: Insets
        let title: String
        let buttons: Int32
        let scale: Int32
        let dark: Bool
        let active: Bool
    }

    private unowned let owner: WaylandEventLoop
    private let shm: OpaquePointer
    private var parts: [Part] = []
    private var painted: Appearance?
    private(set) var insets = Insets()

    init?(owner: WaylandEventLoop, window: WaylandWindow) {
        guard let compositor = owner.compositor, let subcompositor = owner.subcompositor, let shm = owner.sharedMemory else { return nil }
        self.owner = owner
        self.shm = shm
        for side in Side.allCases {
            guard let surface = wl_compositor_create_surface(compositor) else { destroy(); return nil }
            guard let role = wl_subcompositor_get_subsurface(subcompositor, surface, window.surface) else {
                wl_surface_destroy(surface)
                destroy()
                return nil
            }
            wl_subsurface_set_desync(role)
            parts.append(Part(surface: surface, role: role, side: side))
            owner.registerFrame(surface, window: window, side: side)
        }
    }

    func destroy() {
        for part in parts.reversed() {
            owner.forgetFrame(part.surface)
            wl_subsurface_destroy(part.role)
            wl_surface_destroy(part.surface)
        }
        parts.removeAll()
    }

    func setInsets(visible: Bool, resizable: Bool) {
        insets = visible ? Insets(top: 34, border: resizable ? 6 : 0) : Insets()
    }

    func update(width: Int32, height: Int32, scale: Double, title: String, buttons: Int32, dark: Bool, active: Bool) {
        let next = Appearance(width: width, height: height, insets: insets, title: title, buttons: buttons,
                              scale: Int32(min(8, max(1, scale.rounded(.up)))), dark: dark, active: active)
        guard next != painted else { return }
        painted = next
        let border = insets.border
        for part in parts {
            let rect: (x: Int32, y: Int32, w: Int32, h: Int32) = switch part.side {
            case .top: (-border, -insets.top, width + insets.x, insets.top)
            case .left: (-border, 0, border, height)
            case .right: (width, 0, border, height)
            case .bottom: (-border, height, width + insets.x, border)
            }
            if rect.w <= 0 || rect.h <= 0 {
                wl_surface_attach(part.surface, nil, 0, 0)
                wl_surface_commit(part.surface)
            } else {
                wl_subsurface_set_position(part.role, rect.x, rect.y)
                _ = mado_wl_paint_frame(shm, part.surface, rect.w, rect.h, next.scale,
                                        part.side == .top ? title : nil, buttons, dark ? 1 : 0, active ? 1 : 0)
            }
        }
    }

    func action(on side: Side, x: Int32, y: Int32) -> Action? {
        guard let painted, painted.insets.top > 0 else { return nil }
        let width = painted.width + painted.insets.x
        let x = x / 256, y = y / 256
        let border = painted.insets.border
        switch side {
        case .left: return border > 0 ? .resize(.west) : nil
        case .right: return border > 0 ? .resize(.east) : nil
        case .bottom:
            guard border > 0 else { return nil }
            if x < 12 { return .resize(.southWest) }
            if x >= width - 12 { return .resize(.southEast) }
            return .resize(.south)
        case .top:
            if border > 0 && y < border {
                if x < 12 { return .resize(.northWest) }
                if x >= width - 12 { return .resize(.northEast) }
                return .resize(.north)
            }
            if (0..<34).contains(width - x) && painted.buttons & 1 != 0 { return .close }
            if (34..<68).contains(width - x) && painted.buttons & 2 != 0 { return .maximize }
            if (68..<102).contains(width - x) && painted.buttons & 4 != 0 { return .minimize }
            return .move
        }
    }
}
#endif
