#if os(Windows)
import WinSDK

public struct WindowsMessage: Sendable {
    public let window: UInt?
    public let message: UInt32
    public let wParam: UInt
    public let lParam: Int
}

public struct WindowsEventLoopOptions {
    public var dpiAware = true
    /// Return true to suppress dispatching a message to its window procedure.
    public var messageHook: (@MainActor (WindowsMessage) -> Bool)?
    public init() {}
}

public extension DeviceID {
    /// Returns the system device interface name while the device is connected.
    func windowsPersistentIdentifier() -> String? {
        guard let device = HANDLE(bitPattern: value) else { return nil }
        var size: UINT = 0
        guard GetRawInputDeviceInfoW(device, UINT(RIDI_DEVICENAME), nil, &size) != UINT.max, size > 0 else { return nil }
        var name = [WCHAR](repeating: 0, count: Int(size))
        guard GetRawInputDeviceInfoW(device, UINT(RIDI_DEVICENAME), &name, &size) != UINT.max else { return nil }
        return String(decoding: name.prefix { $0 != 0 }, as: UTF16.self)
    }
}

public extension DeviceEvent {
    var windowsPhysicalKey: PhysicalKey? {
        guard case .key(let scanCode, _, _) = self else { return nil }
        return win32PhysicalCodes[scanCode].map(PhysicalKey.code) ?? .unidentified(scanCode)
    }
}

final class Win32RawInput {
    let target: HWND
    private var policy: DeviceEventPolicy = .never
    private var absolutePositions: [DeviceID: (x: Double, y: Double)] = [:]

    init(className: String, module: HINSTANCE) throws {
        let parent = HWND(bitPattern: UInt(bitPattern: -3))
        guard let window = withWideString(className, {
            CreateWindowExW(0, $0, nil, 0, 0, 0, 0, 0, parent, nil, module, nil)
        }) else { throw win32Error("CreateWindowExW for raw input") }
        target = window
    }

    func setPolicy(_ policy: DeviceEventPolicy) throws {
        guard self.policy != policy else { return }
        let flags: DWORD = switch policy {
        case .never: DWORD(RIDEV_REMOVE)
        case .whenFocused: DWORD(RIDEV_DEVNOTIFY)
        case .always: DWORD(RIDEV_DEVNOTIFY | RIDEV_INPUTSINK)
        }
        let registered: HWND? = policy == .never ? nil : target
        let devices = [
            RAWINPUTDEVICE(usUsagePage: 1, usUsage: 2, dwFlags: flags, hwndTarget: registered),
            RAWINPUTDEVICE(usUsagePage: 1, usUsage: 6, dwFlags: flags, hwndTarget: registered),
        ]
        guard RegisterRawInputDevices(devices, UINT(devices.count), UINT(MemoryLayout<RAWINPUTDEVICE>.size)) else {
            throw win32Error("RegisterRawInputDevices")
        }
        self.policy = policy
        if policy == .never { absolutePositions.removeAll() }
    }

    func close() {
        try? setPolicy(.never)
        DestroyWindow(target)
    }

    func receive(_ message: MSG, emit: (DeviceID, DeviceEvent) -> Void) {
        switch message.message {
        case UINT(WM_INPUT_DEVICE_CHANGE):
            let id = DeviceID(UInt(truncatingIfNeeded: message.lParam))
            absolutePositions.removeValue(forKey: id)
            emit(id, message.wParam == WPARAM(GIDC_ARRIVAL) ? .added : .removed)
        case UINT(WM_INPUT):
            guard let handle = HRAWINPUT(bitPattern: UInt(truncatingIfNeeded: message.lParam)) else { return }
            var input = RAWINPUT()
            var size = UINT(MemoryLayout<RAWINPUT>.size)
            let count = GetRawInputData(handle, UINT(RID_INPUT), &input, &size, UINT(MemoryLayout<RAWINPUTHEADER>.size))
            guard count != UINT.max else { return }
            let id = DeviceID(input.header.hDevice.map { UInt(bitPattern: $0) } ?? 0)
            if input.header.dwType == DWORD(RIM_TYPEKEYBOARD) {
                let keyboard = input.data.keyboard
                let flags = UInt32(keyboard.Flags)
                guard keyboard.VKey < 0xff else { return }
                let scan = UInt32(keyboard.MakeCode) | (flags & UInt32(RI_KEY_E0) != 0 ? 0xE000 : 0)
                    | (flags & UInt32(RI_KEY_E1) != 0 ? 0xE100 : 0)
                emit(id, .key(scanCode: scan, virtualKey: UInt32(keyboard.VKey),
                              state: flags & UInt32(RI_KEY_BREAK) == 0 ? .pressed : .released))
            } else if input.header.dwType == DWORD(RIM_TYPEMOUSE) {
                let mouse = input.data.mouse
                if mouse.usFlags & USHORT(MOUSE_MOVE_ABSOLUTE) != 0 {
                    let virtual = mouse.usFlags & USHORT(MOUSE_VIRTUAL_DESKTOP) != 0
                    let width = Double(GetSystemMetrics(virtual ? SM_CXVIRTUALSCREEN : SM_CXSCREEN))
                    let height = Double(GetSystemMetrics(virtual ? SM_CYVIRTUALSCREEN : SM_CYSCREEN))
                    let x = Double(mouse.lLastX) * width / 65535
                    let y = Double(mouse.lLastY) * height / 65535
                    if let previous = absolutePositions.updateValue((x, y), forKey: id),
                       x != previous.x || y != previous.y {
                        emit(id, .mouseMotion(x: x - previous.x, y: y - previous.y))
                    }
                } else if mouse.lLastX != 0 || mouse.lLastY != 0 {
                    emit(id, .mouseMotion(x: Double(mouse.lLastX), y: Double(mouse.lLastY)))
                }
                let flags = UInt16(truncatingIfNeeded: mouse.ulButtons)
                let rawDelta = Int16(bitPattern: UInt16(truncatingIfNeeded: mouse.ulButtons >> 16))
                let amount = Double(rawDelta) / Double(WHEEL_DELTA)
                if flags & UInt16(RI_MOUSE_WHEEL) != 0 { emit(id, .mouseWheel(.lines(x: 0, y: amount))) }
                if flags & UInt16(RI_MOUSE_HWHEEL) != 0 { emit(id, .mouseWheel(.lines(x: amount, y: 0))) }
                let buttons: [MouseButton] = [.left, .right, .middle, .back, .forward]
                for (index, button) in buttons.enumerated() {
                    if flags & (1 << (index * 2)) != 0 { emit(id, .button(button, .pressed)) }
                    if flags & (2 << (index * 2)) != 0 { emit(id, .button(button, .released)) }
                }
            }
        default: break
        }
    }
}
#endif
