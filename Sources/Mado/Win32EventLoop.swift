#if os(Windows)
import Synchronization
import Foundation
import WinSDK

private final class Win32WakeSignal: @unchecked Sendable {
    let handle: HANDLE
    private let pending = Mutex(false)

    init() throws {
        guard let handle = CreateEventW(nil, true, false, nil) else {
            throw win32Error("CreateEventW")
        }
        self.handle = handle
    }

    deinit { CloseHandle(handle) }

    func signal() {
        pending.withLock { pending in
            if !pending {
                pending = true
                SetEvent(handle)
            }
        }
    }

    func take() -> Bool {
        pending.withLock { pending in
            guard pending else { return false }
            pending = false
            ResetEvent(handle)
            return true
        }
    }
}

final class Win32EventLoop {
    private static let running = Mutex(false)
    private let wakeSignal: Win32WakeSignal
    private let dpiAware: Bool
    private let messageHook: ((WindowsMessage) -> Bool)?
    private let module: HINSTANCE
    private let className = "Mado.Swift.Window.\(GetCurrentProcessId())"
    private var registeredClasses: Set<String> = []
    private var previousDPIContext: DPI_AWARENESS_CONTEXT?
    private var clipboard: Win32Clipboard?
    private var rawInput: Win32RawInput?
    private var onDeviceEvent: ((DeviceID, DeviceEvent) -> Void)?
    private var oleAvailable = false
    private var isDragging = false
    private var started = false
    let windowContext = Win32WindowContext()

    init(dpiAware: Bool = true, messageHook: ((WindowsMessage) -> Bool)? = nil) throws {
        guard let module = GetModuleHandleW(nil) else { throw win32Error("GetModuleHandleW") }
        self.module = module
        self.dpiAware = dpiAware
        self.messageHook = messageHook
        self.wakeSignal = try Win32WakeSignal()
    }

    var proxy: EventLoopProxy {
        let signal = wakeSignal
        return EventLoopProxy { signal.signal() }
    }

    func begin() throws {
        let acquired = Self.running.withLock { running in
            guard !running else { return false }
            running = true
            return true
        }
        guard acquired else { throw MadoError.eventLoopAlreadyRunning }
        do { try registerWindowClass(className) }
        catch { Self.running.withLock { $0 = false }; throw error }
        started = true
        oleAvailable = OleInitialize(nil) >= 0
        windowContext.keyboard.warmCurrentLayout()

        // The SDK exposes PER_MONITOR_AWARE_V2 as a pointer-valued macro.
        let perMonitorAwareV2 = DPI_AWARENESS_CONTEXT(bitPattern: -4)
        if dpiAware { previousDPIContext = SetThreadDpiAwarenessContext(perMonitorAwareV2) }
    }

    private func registerWindowClass(_ name: String) throws {
        guard !registeredClasses.contains(name) else { return }
        guard !name.isEmpty, !name.utf16.contains(0) else {
            throw MadoError.operationUnavailable("Invalid Win32 class name")
        }
        var windowClass = WNDCLASSEXW()
        windowClass.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.size)
        windowClass.style = UINT(CS_HREDRAW | CS_VREDRAW)
        windowClass.hInstance = module
        windowClass.lpfnWndProc = madoWindowProcedure
        windowClass.hCursor = LoadCursorW(nil, win32Resource(32512))
        windowClass.hbrBackground = GetSysColorBrush(COLOR_WINDOW)
        let atom = withWideString(name) { name in
            windowClass.lpszClassName = name
            return RegisterClassExW(&windowClass)
        }
        guard atom != 0 else { throw win32Error("RegisterClassExW") }
        registeredClasses.insert(name)
    }

    func end() {
        guard started else { return }
        started = false
        rawInput?.close()
        rawInput = nil
        onDeviceEvent = nil
        clipboard?.close()
        clipboard = nil
        if oleAvailable { OleUninitialize(); oleAvailable = false }
        for name in registeredClasses { withWideString(name) { _ = UnregisterClassW($0, module) } }
        registeredClasses.removeAll()
        if let previousDPIContext { SetThreadDpiAwarenessContext(previousDPIContext) }
        previousDPIContext = nil
        Self.running.withLock { $0 = false }
    }

    func wait(timeout: Duration?) throws {
        let milliseconds: DWORD
        if let timeout {
            let (seconds, attoseconds) = timeout.components
            let fraction = Double(attoseconds) / 1e15
            let duration = Double(seconds) * 1_000 + fraction
            milliseconds = DWORD(min(max(0, duration.rounded(.up)), Double(DWORD.max - 1)))
        } else {
            milliseconds = DWORD.max
        }
        var handle: HANDLE? = wakeSignal.handle
        let result = MsgWaitForMultipleObjectsEx(
            1, &handle, milliseconds, DWORD(QS_ALLINPUT), DWORD(MWMO_INPUTAVAILABLE)
        )
        if result == DWORD.max { throw win32Error("MsgWaitForMultipleObjectsEx") }
    }

    func pumpEvents() -> Bool {
        // Bound each batch so a busy message queue cannot starve app callbacks.
        var message = MSG()
        for _ in 0..<256 {
            guard PeekMessageW(&message, nil, 0, 0, UINT(PM_REMOVE)) else { break }
            if message.message == UINT(WM_QUIT) { return false }
            if let rawInput, rawInput.target == message.hwnd {
                if let onDeviceEvent { rawInput.receive(message, emit: onDeviceEvent) }
                // Dispatch WM_INPUT even after reading it so DefWindowProc releases its data.
            } else if messageHook?(WindowsMessage(window: message.hwnd.map { UInt(bitPattern: $0) },
                message: message.message, wParam: UInt(message.wParam), lParam: Int(message.lParam))) == true { continue }
            let window = message.hwnd.flatMap { windowContext.windows[UInt(bitPattern: $0)]?.window }
            if window != nil && windowContext.keyboard.skipAltGraphCompanion(message) { continue }
            window?.prepareKeyboard(message)
            _ = TranslateMessage(&message)
            _ = DispatchMessageW(&message)
            window?.clearKeyboardPreparation()
        }
        return true
    }

    func takeWakeUp() -> Bool { wakeSignal.take() }

    func listenToDevices(_ policy: DeviceEventPolicy, _ emit: @escaping (DeviceID, DeviceEvent) -> Void) throws {
        if rawInput == nil && policy != .never { rawInput = try Win32RawInput(className: className, module: module) }
        try rawInput?.setPolicy(policy)
        onDeviceEvent = policy == .never ? nil : emit
    }

    func availableMonitors() -> [Monitor] { win32Monitors() }

    func setClipboardText(_ text: String) throws { try openClipboard().setText(text) }
    func setClipboardItems(_ items: [WindowsTransferItem]) throws { try openClipboard().setItems(items) }
    func clipboardFormats() throws -> [WindowsTransferFormat] { try openClipboard().formats() }
    func clipboardItem(_ format: WindowsTransferFormat) throws -> Data? { try openClipboard().item(format) }

    func startDrag(_ items: [WindowsTransferItem], actions: WindowsDragActions) throws -> WindowsDragResult {
        guard oleAvailable else { throw MadoError.operationUnavailable("OLE drag-and-drop apartment") }
        guard !isDragging else { throw MadoError.operationUnavailable("Nested OLE drag operation") }
        isDragging = true
        defer { isDragging = false }
        return try win32StartDrag(items, actions: actions)
    }

    func clipboardText() throws(MadoError) -> String? { try openClipboard().text() }

    private func openClipboard() throws(MadoError) -> Win32Clipboard {
        if let clipboard { return clipboard }
        let clipboard = try Win32Clipboard(className: className, module: module)
        self.clipboard = clipboard
        return clipboard
    }

    func makeWindow(
        _ attributes: WindowAttributes,
        events: @escaping (WindowEvent) -> Void
    ) throws -> Win32Window {
        let window = Win32Window(context: windowContext, attributes: attributes, events: events)
        let name = attributes.windows.className ?? className
        try registerWindowClass(name)
        try window.create(className: name, module: module, oleAvailable: oleAvailable)
        return window
    }
}

extension Win32EventLoop: NativeEventLoop {
    @MainActor
    convenience init(options: WindowsEventLoopOptions) throws {
        let hook = options.messageHook.map { handler in
            { (message: WindowsMessage) in MainActor.assumeIsolated { handler(message) } }
        }
        try self.init(dpiAware: options.dpiAware, messageHook: hook)
    }

    @MainActor
    func requestClipboardText(_ reply: @escaping ClipboardReply) {
        do { reply(.success(try clipboardText())) }
        catch { reply(.failure(error)) }
    }

    func createWindow(_ attributes: WindowAttributes, events: @escaping (WindowEvent) -> Void) throws -> any NativeWindow {
        try makeWindow(attributes, events: events)
    }
}

func win32Error(_ operation: String) -> MadoError {
    .systemCall(operation, code: GetLastError())
}

func win32Resource(_ id: UInt16) -> UnsafePointer<WCHAR>? {
    UnsafePointer(bitPattern: UInt(id))
}

func withWideString<Result>(_ string: String, _ body: (UnsafePointer<WCHAR>) -> Result) -> Result {
    Array(string.utf16 + [0]).withUnsafeBufferPointer { body($0.baseAddress!) }
}
#endif
