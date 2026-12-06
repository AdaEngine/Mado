import Foundation
import Mado
#if os(visionOS)
import UIKit
#endif
#if os(Linux)
import CWaylandDemo
#endif

@MainActor
final class Demo: ApplicationHandler {
    private var window: Window?
    #if os(visionOS)
    private weak var surfaceLabel: UILabel?
    #endif
    #if os(Windows) || os(WASI) || os(Linux)
    private var imeEnabled = false
    #endif
    private(set) var startupError: (any Error)?

    func canCreateSurfaces(_ eventLoop: ActiveEventLoop) {
        do {
            let window = try eventLoop.createWindow(WindowAttributes(
                title: "Mado Demo",
                surfaceSize: .logical(LogicalSize(width: 720, height: 480)),
                minSurfaceSize: .logical(LogicalSize(width: 320, height: 240))
            ))
            #if os(visionOS)
            guard case .uiKit(let handle) = window.nativeHandle else {
                throw MadoError.operationUnavailable("The visionOS window has no UIKit surface")
            }
            let view = Unmanaged<UIView>.fromOpaque(handle).takeUnretainedValue()
            let label = UILabel()
            label.text = "Mado · visionOS"
            label.font = .preferredFont(forTextStyle: .title1)
            label.numberOfLines = 0
            label.textAlignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            ])
            surfaceLabel = label
            #endif
            self.window = window
            window.requestRedraw()
            print("Mado window opened. Resize it or type with the keyboard.")
            if let monitor = window.currentMonitor {
                print("Monitor \(monitor.name) · \(monitor.size.width) × \(monitor.size.height) pixels")
            }
        } catch {
            startupError = error
            eventLoop.exit()
        }
    }

    func windowEvent(_ eventLoop: ActiveEventLoop, windowID: WindowID, event: WindowEvent) {
        guard windowID == window?.id else { return }
        switch event {
        case .surfaceResized(let size):
            #if os(visionOS)
            surfaceLabel?.text = "Mado · visionOS\n\(size.width) × \(size.height) px"
            #endif
            print("Surface: \(size.width) × \(size.height) pixels")
        case .textInput(let text):
            print("Text: \(text)")
        #if os(Windows) || os(WASI) || os(Linux)
        case .keyboardInput(let key) where key.state == .pressed && !key.isRepeat
            && isIMEKey(key):
            guard let window else { return }
            do {
                try window.setIMECursorArea(position: PhysicalPosition(x: 24, y: 24),
                                            size: PhysicalSize(width: 1, height: 24))
                try window.setIMEEnabled(!imeEnabled)
                imeEnabled.toggle()
            } catch { print("IME: \(error.localizedDescription)") }
        case .ime(let ime):
            switch ime {
            case .enabled: print("IME enabled")
            case .disabled: print("IME disabled")
            case .preedit(let text, _): print("Preedit: \(text)")
            case .commit(let text): print("Committed: \(text)")
            case .deleteSurrounding(let before, let after): print("Delete: \(before) before, \(after) after")
            }
        #endif
        case .filesDropped(let files):
            for file in files { print("Dropped: \(file)") }
        case .touch(let touch) where touch.phase == .started:
            print("Touch: \(touch.position.x), \(touch.position.y)")
        #if os(Linux)
        case .redrawRequested:
            if let window, case .wayland(let display, let surface) = window.nativeHandle {
                let size = window.surfaceSize
                _ = mado_wl_demo_paint(display, surface, Int32(clamping: size.width), Int32(clamping: size.height), 0x00e9f2f7)
            }
        #endif
        case .closeRequested:
            eventLoop.exit()
        default:
            break
        }
    }

    private func isIMEKey(_ key: KeyEvent) -> Bool {
        #if os(Linux)
        return key.nativeKeyCode == 0xffbf
        #else
        return key.key == "F2" || key.nativeKeyCode == 0x71
        #endif
    }
}

@MainActor
private func startDemo() {
    let application = Demo()
    do {
        #if os(Linux)
        let backend: LinuxBackend = CommandLine.arguments.contains("--wayland") ? .wayland : .automatic
        try EventLoop(linuxBackend: backend).runApp(application)
        #else
        try EventLoop().runApp(application)
        #endif
        if let error = application.startupError { throw error }
    } catch {
        print("MadoDemo: \(error.localizedDescription)")
        #if !os(WASI)
        exit(EXIT_FAILURE)
        #endif
    }
}

#if os(WASI)
@_expose(wasm, "mado_start") @_cdecl("mado_start")
public func madoStart() { MainActor.assumeIsolated { startDemo() } }
#else
startDemo()
#endif
