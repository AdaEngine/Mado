import CAndroidDemo
import Foundation
import Mado

@MainActor
private final class Demo: ApplicationHandler {
    private var window: Window?
    private var color: UInt32 = 0xffc28c39

    func resumed(_ loop: ActiveEventLoop) { mado_demo_log("resumed") }
    func suspended(_ loop: ActiveEventLoop) { mado_demo_log("suspended") }
    func destroySurfaces(_ loop: ActiveEventLoop) { mado_demo_log("surface released") }

    func canCreateSurfaces(_ loop: ActiveEventLoop) {
        do {
            if window == nil { window = try loop.createWindow(WindowAttributes(title: "Mado Android Demo")) }
            mado_demo_log("surface ready")
            window?.requestRedraw()
        } catch {
            mado_demo_log(String(describing: error))
            loop.exit()
        }
    }

    func windowEvent(_ loop: ActiveEventLoop, windowID: WindowID, event: WindowEvent) {
        switch event {
        case .surfaceResized(let size):
            mado_demo_log("surface \(size.width) by \(size.height)")
        case .touch(let touch) where touch.phase == .started:
            color = color == 0xffc28c39 ? 0xff7c3ca8 : 0xffc28c39
            mado_demo_log("touch \(touch.position.x),\(touch.position.y)")
            do {
                try window?.setIMECursorArea(position: PhysicalPosition(x: 24, y: 24), size: PhysicalSize(width: 8, height: 36))
                try window?.setIMEEnabled(true)
            } catch { mado_demo_log(String(describing: error)) }
            window?.requestRedraw()
        case .ime(let ime):
            switch ime {
            case .enabled: mado_demo_log("IME enabled")
            case .disabled: mado_demo_log("IME disabled")
            case .preedit(let text, let cursor): mado_demo_log("Preedit: \(text), cursor: \(String(describing: cursor))")
            case .commit(let text): mado_demo_log("Committed: \(text)")
            case .deleteSurrounding(let before, let after): mado_demo_log("Delete: \(before) before, \(after) after")
            }
        case .redrawRequested:
            if case .android(let handle) = window?.nativeHandle { mado_demo_paint(handle, color) }
        case .filesDropped(let paths):
            color = 0xff4a9253
            window?.requestRedraw()
            for path in paths {
                do {
                    let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
                    defer { try? file.close() }
                    mado_demo_log("Dropped: \(path) (\(try file.seekToEnd()) bytes)")
                } catch {
                    mado_demo_log("Cannot open dropped file: \(error)")
                }
            }
        case .closeRequested:
            mado_demo_log("close requested")
            loop.exit()
        default: break
        }
    }
}

@_cdecl("ANativeActivity_onCreate")
public func createMadoActivity(_ activity: UnsafeMutableRawPointer?, _ savedState: UnsafeMutableRawPointer?, _ size: Int) {
    guard let activity else { return }
    let address = UInt(bitPattern: activity)
    MainActor.assumeIsolated {
        guard let activity = UnsafeMutableRawPointer(bitPattern: address) else { return }
        do { try AndroidActivityHost.run(Demo(), activity: activity) }
        catch { mado_demo_log(String(describing: error)) }
    }
}
