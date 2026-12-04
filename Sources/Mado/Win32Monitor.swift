#if os(Windows)
import WinSDK

public struct WindowsVideoMode: Equatable, Sendable {
    public let monitor: Monitor
    public let size: PhysicalSize
    public let bitDepth: UInt32
    public let refreshRateMillihertz: UInt32

    public static func available(on monitor: Monitor) -> [WindowsVideoMode] {
        var index: DWORD = 0
        var result: [WindowsVideoMode] = []
        while let mode = win32DisplaySettings(monitor.name, index) {
            index += 1
            guard mode.dmPelsWidth > 0, mode.dmPelsHeight > 0 else { continue }
            let value = WindowsVideoMode(monitor: monitor,
                size: PhysicalSize(width: mode.dmPelsWidth, height: mode.dmPelsHeight),
                bitDepth: mode.dmBitsPerPel,
                refreshRateMillihertz: UInt32(clamping: UInt64(mode.dmDisplayFrequency) * 1000))
            if !result.contains(value) { result.append(value) }
        }
        return result
    }

    func settings() -> DEVMODEW {
        var result = DEVMODEW()
        result.dmSize = WORD(MemoryLayout<DEVMODEW>.size)
        result.dmPelsWidth = size.width
        result.dmPelsHeight = size.height
        result.dmBitsPerPel = bitDepth
        result.dmDisplayFrequency = refreshRateMillihertz / 1000
        result.dmFields = DWORD(DM_PELSWIDTH | DM_PELSHEIGHT | DM_BITSPERPEL)
        if result.dmDisplayFrequency > 1 { result.dmFields |= DWORD(DM_DISPLAYFREQUENCY) }
        return result
    }
}

func win32DisplaySettings(_ name: String, _ index: DWORD) -> DEVMODEW? {
    var mode = DEVMODEW()
    mode.dmSize = WORD(MemoryLayout<DEVMODEW>.size)
    return withWideString(name) { EnumDisplaySettingsW($0, index, &mode) } ? mode : nil
}

func win32MonitorHandle(named name: String) -> HMONITOR? {
    win32MonitorHandles().first { win32Monitor($0)?.name == name }
}

private final class Win32MonitorList {
    var handles: [HMONITOR] = []
}

func win32Monitors() -> [Monitor] {
    win32MonitorHandles().compactMap { win32Monitor($0) }
}

private func win32MonitorHandles() -> [HMONITOR] {
    let list = Win32MonitorList()
    EnumDisplayMonitors(nil, nil, { handle, _, _, data in
        if let handle, let context = UnsafeRawPointer(bitPattern: Int(truncatingIfNeeded: data)) {
            Unmanaged<Win32MonitorList>.fromOpaque(context).takeUnretainedValue().handles.append(handle)
        }
        return true
    }, LPARAM(Int(bitPattern: Unmanaged.passUnretained(list).toOpaque())))
    return list.handles
}

func win32Monitor(_ handle: HMONITOR) -> Monitor? {
    var info = MONITORINFOEXW()
    info.cbSize = DWORD(MemoryLayout<MONITORINFOEXW>.size)
    let found = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: MONITORINFO.self, capacity: 1) { GetMonitorInfoW(handle, $0) }
    }
    guard found else { return nil }
    let device = withUnsafeBytes(of: info.szDevice) { bytes in
        String(decoding: bytes.bindMemory(to: WCHAR.self).prefix { $0 != 0 }, as: UTF16.self)
    }
    var settings = DEVMODEW()
    settings.dmSize = WORD(MemoryLayout<DEVMODEW>.size)
    let hasMode = withWideString(device) { EnumDisplaySettingsW($0, DWORD.max, &settings) }
    var dpiX: UINT = 96
    var dpiY: UINT = 96
    let dpiResult = GetDpiForMonitor(handle, MDT_EFFECTIVE_DPI, &dpiX, &dpiY)
    let scale = dpiResult >= 0 && dpiX > 0 ? Double(dpiX) / 96 : 1
    let bounds = info.rcMonitor
    return Monitor(
        name: device,
        position: PhysicalPosition(x: bounds.left, y: bounds.top),
        size: PhysicalSize(width: UInt32(clamping: Int64(bounds.right) - Int64(bounds.left)),
                           height: UInt32(clamping: Int64(bounds.bottom) - Int64(bounds.top))),
        scaleFactor: scale,
        refreshRateMillihertz: hasMode && settings.dmDisplayFrequency > 1
            ? UInt32(clamping: UInt64(settings.dmDisplayFrequency) * 1_000) : nil,
        isPrimary: info.dwFlags & DWORD(MONITORINFOF_PRIMARY) != 0
    )
}
#endif
