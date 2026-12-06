#if os(Windows)
import Mado
import Testing
import WinSDK

@Suite(.serialized)
struct WindowsNativeTests {
    @Test func nonActivatingPopupUsesNativeStyleAndMouseActivationResult() throws {
        let loop = try WindowsThreadEventLoop()
        try loop.runApp(NonActivatingWindowHandler())
    }
}

private final class NonActivatingWindowHandler: WindowsThreadApplicationHandler {
    func canCreateSurfaces(_ loop: WindowsThreadActiveEventLoop) {
        defer { loop.exit() }
        do {
            var attributes = WindowAttributes(isVisible: false, hasDecorations: false)
            attributes.windows.kind = .popup
            attributes.windows.activate = false
            let window = try loop.createWindow(attributes)
            guard case .win32(let pointer) = window.nativeHandle else {
                Issue.record("Expected an HWND")
                return
            }
            let handle = HWND(OpaquePointer(pointer))
            let style = GetWindowLongW(handle, GWL_EXSTYLE)
            #expect(style & Int32(WS_EX_NOACTIVATE) != 0)
            let result = SendMessageW(handle, UINT(WM_MOUSEACTIVATE), 0, LPARAM(HTCLIENT | WM_LBUTTONDOWN << 16))
            #expect(result == LRESULT(MA_NOACTIVATE))
        } catch {
            Issue.record(error)
        }
    }

    func windowEvent(_ loop: WindowsThreadActiveEventLoop, windowID: WindowID, event: WindowEvent) {}
}
#endif
