#if os(Linux)
import CX11
import Foundation

func x11Scale(_ display: OpaquePointer) -> Double {
    if let configured = ProcessInfo.processInfo.environment["MADO_X11_SCALE_FACTOR"],
       let value = Double(configured), value.isFinite && value > 0 { return value }
    guard let resource = XResourceManagerString(display) else { return 1 }
    for line in String(cString: resource).split(whereSeparator: \.isNewline) {
        let pair = line.split(separator: ":", maxSplits: 1)
        if pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces) == "Xft.dpi",
           let dpi = Double(pair[1].trimmingCharacters(in: .whitespaces)), dpi.isFinite && dpi > 0 { return dpi / 96 }
    }
    return 1
}

func x11Monitors(_ display: OpaquePointer, screen selectedScreen: Int32? = nil) -> [Monitor] {
    let screen = selectedScreen ?? XDefaultScreen(display)
    let root = XRootWindow(display, screen)
    var major: Int32 = 0
    var minor: Int32 = 0
    if XRRQueryVersion(display, &major, &minor) != 0 && (major > 1 || (major == 1 && minor >= 5)) {
        var count: Int32 = 0
        if let monitors = XRRGetMonitors(display, root, 1, &count) {
            defer { XRRFreeMonitors(monitors) }
            let resources = XRRGetScreenResourcesCurrent(display, root)
            defer { if let resources { XRRFreeScreenResources(resources) } }
            let list = (0..<Int(max(count, 0))).map { index in
                let info = monitors[index]
                let name: String
                if let text = XGetAtomName(display, info.name) {
                    name = String(cString: text)
                    XFree(text)
                } else {
                    name = "X11 monitor \(index + 1)"
                }
                return Monitor(
                    name: name,
                    position: PhysicalPosition(x: info.x, y: info.y),
                    size: PhysicalSize(width: UInt32(clamping: info.width), height: UInt32(clamping: info.height)),
                    scaleFactor: x11Scale(display),
                    refreshRateMillihertz: resources.flatMap { x11RefreshRate(display, monitor: info, resources: $0) },
                    isPrimary: info.primary != 0
                )
            }
            if !list.isEmpty { return list }
        }
    }
    return [Monitor(name: "X11 screen \(screen)", position: PhysicalPosition(x: 0, y: 0),
                    size: PhysicalSize(width: UInt32(clamping: XDisplayWidth(display, screen)),
                                       height: UInt32(clamping: XDisplayHeight(display, screen))),
                    scaleFactor: x11Scale(display), refreshRateMillihertz: nil, isPrimary: true)]
}

private func x11RefreshRate(
    _ display: OpaquePointer, monitor: XRRMonitorInfo, resources: UnsafeMutablePointer<XRRScreenResources>
) -> UInt32? {
    guard let outputs = monitor.outputs, let modes = resources.pointee.modes else { return nil }
    for index in 0..<Int(max(monitor.noutput, 0)) {
        guard let output = XRRGetOutputInfo(display, resources, outputs[index]) else { continue }
        defer { XRRFreeOutputInfo(output) }
        guard output.pointee.crtc != 0,
              let crtc = XRRGetCrtcInfo(display, resources, output.pointee.crtc) else { continue }
        defer { XRRFreeCrtcInfo(crtc) }
        let allModes = UnsafeBufferPointer(start: modes, count: Int(max(resources.pointee.nmode, 0)))
        if let mode = allModes.first(where: { $0.id == crtc.pointee.mode }), let rate = x11RefreshRate(mode) { return rate }
    }
    return nil
}

func x11RefreshRate(_ mode: XRRModeInfo) -> UInt32? {
    guard mode.dotClock != 0 && mode.hTotal != 0 && mode.vTotal != 0 else { return nil }
    var rate = Double(mode.dotClock) * 1_000 / (Double(mode.hTotal) * Double(mode.vTotal))
    if mode.modeFlags & UInt(RR_Interlace) != 0 { rate *= 2 }
    if mode.modeFlags & UInt(RR_DoubleScan) != 0 { rate /= 2 }
    return UInt32(min(rate.rounded(), Double(UInt32.max)))
}

func x11Monitor(containing position: PhysicalPosition, size: PhysicalSize, monitors: [Monitor]) -> Monitor? {
    let left = Double(position.x)
    let top = Double(position.y)
    let right = left + Double(size.width)
    let bottom = top + Double(size.height)
    var best: Monitor?
    var largestOverlap = -1.0
    var nearestDistance = Double.infinity
    for monitor in monitors {
        let monitorLeft = Double(monitor.position.x)
        let monitorTop = Double(monitor.position.y)
        let monitorRight = monitorLeft + Double(monitor.size.width)
        let monitorBottom = monitorTop + Double(monitor.size.height)
        let overlap = max(0, min(right, monitorRight) - max(left, monitorLeft))
            * max(0, min(bottom, monitorBottom) - max(top, monitorTop))
        let xDistance = max(monitorLeft - right, left - monitorRight, 0)
        let yDistance = max(monitorTop - bottom, top - monitorBottom, 0)
        let distance = xDistance * xDistance + yDistance * yDistance
        if overlap > largestOverlap || (overlap == largestOverlap && distance < nearestDistance) {
            best = monitor
            largestOverlap = overlap
            nearestDistance = distance
        }
    }
    return best
}
#endif
