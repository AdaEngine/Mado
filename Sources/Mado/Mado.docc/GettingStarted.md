# Getting started

Create a desktop window and handle its events.

## Add the package

In your `Package.swift`, add the package to `dependencies` and the product to your target. The following dependency tracks the repository's `main` branch.

```swift
dependencies: [
    .package(url: "https://github.com/AdaEngine/Mado.git", branch: "main")
]
```

```swift
.executableTarget(
    name: "Example",
    dependencies: [.product(name: "Mado", package: "Mado")]
)
```

Windows needs the Windows SDK. On Linux, install the X11 and Wayland development libraries listed in the [repository README](https://github.com/AdaEngine/Mado#run-the-desktop-demo). The [Android and WebAssembly guide](doc:AndroidAndWebAssembly) describes their host setup.

## Create and close a window

Call ``ActiveEventLoop/createWindow(_:)`` when your handler receives `canCreateSurfaces`. Keep the returned ``Window`` to update it and obtain its native handle. To close the application, call ``ActiveEventLoop/exit()`` when you receive the window's close request.

```swift
import Mado

@MainActor
final class ExampleApp: ApplicationHandler {
    private var window: Window?

    func canCreateSurfaces(_ eventLoop: ActiveEventLoop) {
        do {
            let attributes = WindowAttributes(
                title: "Mado example",
                surfaceSize: .logical(LogicalSize(width: 720, height: 480))
            )
            window = try eventLoop.createWindow(attributes)
            window?.requestRedraw()
        } catch {
            print(error)
            eventLoop.exit()
        }
    }

    func windowEvent(_ eventLoop: ActiveEventLoop, windowID: WindowID, event: WindowEvent) {
        guard window?.id == windowID else { return }
        switch event {
        case .surfaceResized(let size):
            print("Surface: \(size.width) × \(size.height) pixels")
        case .closeRequested:
            eventLoop.exit()
        default:
            break
        }
    }
}

@main
struct Example {
    @MainActor
    static func main() throws {
        try EventLoop().runApp(ExampleApp())
    }
}
```

The example shows the window lifecycle. To display your own content, connect a renderer using the native handle and present a frame. The `MadoDemo` executable includes a Wayland renderer and presents a buffer. For the rendering contract, see <doc:EventLoopsAndRendering>.

On Linux, `EventLoop(linuxBackend: .x11)` and `EventLoop(linuxBackend: .wayland)` select the backend explicitly. For the included Wayland demo, run `swift run MadoDemo --wayland`.
