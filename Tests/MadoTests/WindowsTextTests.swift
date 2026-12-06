#if os(Windows)
import Mado
import Testing
import WinSDK

extension WindowsNativeTests {
    @Test func nativeBackspacePreservesTextEventOrder() throws {
        let loop = try WindowsThreadEventLoop()
        let handler = NativeTextSequence()
        try loop.runApp(handler)
        #expect(handler.text == ["a", "\u{8}", "b"])
    }
}

private final class NativeTextSequence: WindowsThreadApplicationHandler {
    var text: [String] = []

    func canCreateSurfaces(_ loop: WindowsThreadActiveEventLoop) {
        do {
            let window = try loop.createWindow(WindowAttributes(isVisible: false))
            guard case .win32(let pointer) = window.nativeHandle else {
                Issue.record("Expected an HWND")
                loop.exit()
                return
            }
            let handle = HWND(OpaquePointer(pointer))
            _ = SendMessageW(handle, UINT(WM_CHAR), 0x61, 0)
            _ = SendMessageW(handle, UINT(WM_CHAR), 0x08, 0)
            _ = SendMessageW(handle, UINT(WM_CHAR), 0x62, 0)
        } catch {
            Issue.record(error)
            loop.exit()
        }
    }

    func windowEvent(_ loop: WindowsThreadActiveEventLoop, windowID: WindowID, event: WindowEvent) {
        if case .textInput(let value) = event { text.append(value) }
    }

    func aboutToWait(_ loop: WindowsThreadActiveEventLoop) { loop.exit() }
}
#endif
