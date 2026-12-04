#if os(Linux)
import CX11
import Foundation

public struct X11VideoMode: Equatable, Sendable {
    public let size: PhysicalSize
    public let refreshRateMillihertz: UInt32?
    public let isCurrent: Bool
    let displayID: UUID
    let root: UInt
    let crtc: RRCrtc
    let mode: RRMode
}

struct X11CrtcConfiguration {
    let root: UInt
    let crtc: RRCrtc
    let x: Int32
    let y: Int32
    let mode: RRMode
    let rotation: Rotation
    let outputs: [RROutput]

    func apply(on display: OpaquePointer, mode next: RRMode) throws {
        guard let resources = XRRGetScreenResourcesCurrent(display, root) else {
            throw MadoError.operationUnavailable("X11 RandR screen resources")
        }
        defer { XRRFreeScreenResources(resources) }
        let outputIDs = outputs.map { UInt32(truncatingIfNeeded: $0) }
        let result = mado_x11_configure_crtc(display, crtc, resources.pointee.configTimestamp, Int16(clamping: x),
                                             Int16(clamping: y), next, rotation, outputIDs, UInt32(outputIDs.count))
        guard result == Success else { throw MadoError.systemCall("XRRSetCrtcConfig", code: UInt32(bitPattern: result)) }
    }
}

func x11CrtcConfiguration(_ display: OpaquePointer, root: UInt, crtc: RRCrtc) -> X11CrtcConfiguration? {
    guard let resources = XRRGetScreenResourcesCurrent(display, root) else { return nil }
    defer { XRRFreeScreenResources(resources) }
    let ids = UnsafeBufferPointer(start: resources.pointee.crtcs, count: Int(resources.pointee.ncrtc))
    guard ids.contains(crtc), let info = XRRGetCrtcInfo(display, resources, crtc) else { return nil }
    defer { XRRFreeCrtcInfo(info) }
    let value = info.pointee
    guard value.mode != 0, value.noutput > 0 else { return nil }
    let outputs = Array(UnsafeBufferPointer(start: value.outputs, count: Int(value.noutput)))
    return X11CrtcConfiguration(root: root, crtc: crtc, x: value.x, y: value.y,
                                mode: value.mode, rotation: value.rotation, outputs: outputs)
}

func queryX11VideoModes(_ display: OpaquePointer, displayID: UUID, root: UInt, monitor: Monitor) -> [X11VideoMode] {
    var major: Int32 = 0, minor: Int32 = 0
    guard XRRQueryVersion(display, &major, &minor) != 0, major > 1 || (major == 1 && minor >= 3),
          let resources = XRRGetScreenResourcesCurrent(display, root) else { return [] }
    defer { XRRFreeScreenResources(resources) }
    let available = resources.pointee
    let outputs = UnsafeBufferPointer(start: available.outputs, count: Int(available.noutput))
    let modes = UnsafeBufferPointer(start: available.modes, count: Int(available.nmode))
    var result: [X11VideoMode] = []
    for output in outputs {
        guard let info = XRRGetOutputInfo(display, resources, output) else { continue }
        defer { XRRFreeOutputInfo(info) }
        let state = info.pointee
        guard state.crtc != 0, let crtc = XRRGetCrtcInfo(display, resources, state.crtc) else { continue }
        defer { XRRFreeCrtcInfo(crtc) }
        let current = crtc.pointee
        guard current.x >= monitor.position.x, current.y >= monitor.position.y,
              Int64(current.x) < Int64(monitor.position.x) + Int64(monitor.size.width),
              Int64(current.y) < Int64(monitor.position.y) + Int64(monitor.size.height) else { continue }
        let rotates = current.rotation & UInt16(RR_Rotate_90 | RR_Rotate_270) != 0
        let supported = Set(UnsafeBufferPointer(start: state.modes, count: Int(state.nmode)))
        for mode in modes where supported.contains(mode.id) {
            if result.contains(where: { $0.crtc == state.crtc && $0.mode == mode.id }) { continue }
            let size = PhysicalSize(width: rotates ? mode.height : mode.width, height: rotates ? mode.width : mode.height)
            result.append(X11VideoMode(size: size, refreshRateMillihertz: x11RefreshRate(mode), isCurrent: current.mode == mode.id,
                                       displayID: displayID, root: root, crtc: state.crtc, mode: mode.id))
        }
    }
    return result.sorted { lhs, rhs in
        if lhs.isCurrent != rhs.isCurrent { return lhs.isCurrent }
        if lhs.size.width != rhs.size.width { return lhs.size.width > rhs.size.width }
        if lhs.size.height != rhs.size.height { return lhs.size.height > rhs.size.height }
        return (lhs.refreshRateMillihertz ?? 0) > (rhs.refreshRateMillihertz ?? 0)
    }
}
#endif
