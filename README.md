# Mado

Mado is a winit-inspired Swift library for creating windows and handling input on Windows, Linux (X11 and Wayland), macOS, iOS, visionOS, Android, and the web via WebAssembly. It provides event loops, input and IME events, clipboard and drag-and-drop APIs, and native surface handles for renderers.

The API is modeled on [winit 0.31](https://github.com/rust-windowing/winit). Feature availability varies by backend.

## Add Mado to a Swift package

Add the repository to your package dependencies.

```swift
.package(url: "https://github.com/AdaEngine/Mado.git", branch: "main")
```

Add the library to the target that imports it.

```swift
.product(name: "Mado", package: "Mado")
```

## Run the desktop demo

The package requires Swift 6.0 or later. The desktop, Android, and WebAssembly builds have been checked with Swift 6.3.1.

On Windows, install the Windows SDK with the Swift toolchain prerequisites. On Ubuntu or Debian, install the development packages for both Linux backends.

```sh
sudo apt install libx11-dev libx11-xcb-dev libxrandr-dev libxcb1-dev \
  libxcb-randr0-dev libxi-dev libxext-dev libxcursor-dev \
  libwayland-dev libxkbcommon-dev libcairo2-dev
```

From the Mado checkout, run the demo.

```sh
swift run MadoDemo
```

Mado selects X11 when `DISPLAY` is set. To select Wayland explicitly, run `swift run MadoDemo --wayland`. On the desktop and web, F2 toggles IME in the demo.

## iOS input

Enable `.doubleTap` with `window.setUIKitGestures([.doubleTap])` and listen for
`WindowEvent.doubleTapGesture`. Gesture recognition is opt-in. Apple Pencil
contact is delivered as `WindowEvent.pen` (including pressure and tilt when
available), not as a second finger touch. Hover and Pencil accessory gestures
are not part of this contact API.

To compose text with the system keyboard, call `setIMEEnabled(true)` and provide
`setIMESurroundingText(_:selection:)` and `setIMECursorArea(position:size:)` from
your editor. The application owns the document: render `IMEEvent.preedit`
provisionally, apply `commit` to the current selection, and handle
`deleteSurrounding`, `uiKitTextReplacement`, and `uiKitTextSelectionChanged`.
Text ranges are UTF-8 byte offsets. Refresh the surrounding text after applying
an edit. UIKit geometry is limited to the caret rectangle supplied by the editor.

## Run the Apple Vision Pro demo

Mado supports a standard 2D window on visionOS 1.0 or later. Run `EventLoop.runApp`
from your app entry point with a scene manifest; Mado starts `UIApplicationMain`.
Create your window in `ApplicationHandler.canCreateSurfaces` and use the borrowed
`.uiKit` `UIView` handle while the surface is live. visionOS manages the window
geometry; Mado does not expose a physical monitor, fullscreen mode, immersive
spaces, or raw eye or hand tracking.

Generate the Xcode project with `xcodegen generate --spec Apple/project.yml` and
select `MadoDemoVision` and a compatible visionOS simulator. On an Apple Silicon
Mac where the simulator boots but Xcode cannot resolve its destination, run
`bash Apple/build-vision-demo.sh` to build the simulator bundle at
`.build/vision-demo/MadoDemoVision.app`. This requires the visionOS Simulator SDK
and does not build for a physical device.

## Platform support

| Platform | Window or surface | Input and data transfer |
|---|---|---|
| Windows | Win32 windows, DWM settings, window-thread event loops | Raw Input, pen, IME, multi-format clipboard, OLE drag and drop |
| Linux X11 | X11 windows, XRandR modes, worker-thread event loops | XInput2, XIM and Compose, PRIMARY, XDND |
| Linux Wayland | Wayland surfaces, fractional scaling, popups and dialogs, worker-thread event loops | Text input, gestures, tablet tools and pads, clipboard, drag and drop |
| visionOS | UIKit window scene and borrowed UIView | UIKit-delivered touch events, basic text input and clipboard |
| Android | One native surface per activity | Touch, system keyboard and IME, text clipboard, dropped files copied to the app cache |
| Web | HTML canvas and a WebAssembly event loop | DOM input, IME, browser clipboard, and access to dropped `File` objects |

Availability depends on the window manager, compositor protocols, device driver, or browser permissions. See the platform guides for the corresponding API and requirements.

## Documentation

- [Getting started](Sources/Mado/Mado.docc/GettingStarted.md) shows how to create a desktop window and route events.
- [Event loops and rendering](Sources/Mado/Mado.docc/EventLoopsAndRendering.md) covers redraws, surface lifetimes, and native handles.
- [Desktop backends](Sources/Mado/Mado.docc/DesktopBackends.md) covers Windows, X11, Wayland, and worker-thread event loops.
- [Input and data transfer](Sources/Mado/Mado.docc/InputAndDataTransfer.md) covers keyboards, IME, tablets, clipboard, and drag and drop.
- [Android and WebAssembly](Sources/Mado/Mado.docc/AndroidAndWebAssembly.md) includes the demo build commands and host integration.

The [DocC catalog](Sources/Mado/Mado.docc/Mado.md) organizes the guides alongside the generated Swift API reference. Swift Package Index documentation is configured in [.spi.yml](.spi.yml).

## License

Mado is distributed under the [Apache License 2.0](LICENSE).
