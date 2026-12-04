# Desktop backends

Configure platform-specific windows on Windows, X11, and Wayland.

## Windows

Use `WindowAttributes.windows` for ownership, child windows, popup and dialog configuration, menus, icons, and DWM attributes. `WindowsWindowPositioner` anchors an owned popup and adjusts it to fit the monitor work area. `EventLoop(windows:)` accepts DPI settings and an optional Win32 message hook.

Use the Windows window extensions to configure resize limits, caption buttons and colors, window levels, icons, cursor grabs, and system moves or resizing. Query modes with `WindowsVideoMode.available(on:)`. Use `setBorderlessFullscreen(on:)` with the current display mode, or `setExclusiveFullscreen` to switch modes. Mado restores the saved mode when leaving exclusive fullscreen or destroying the window. DWM options depend on the Windows version.

Create a `WindowsThreadEventLoop` on the thread that owns the windows and conform to `WindowsThreadApplicationHandler`. Mado permits one active Win32 loop per process.

## X11

Use `WindowAttributes.linux` to set the X11 application class, screen, visual, parent, dialog relationship, and window types. Mado reads the scale from `MADO_X11_SCALE_FACTOR` or `Xft.dpi`. Window manager support determines which placement, maximization, and menu requests take effect.

Use `x11VideoModes()` to list XRandR modes. `setExclusiveFullscreen` applies a selected mode and restores the previous one when leaving exclusive fullscreen. XInput2 provides raw device events and supplies tablet and touch data where the server and driver support them.

## Wayland

Use `WindowAttributes.linux.waylandRole` to open a dialog or popup with a window from the same loop. Modal dialogs require `xdg-dialog`. Repositioning a popup requires version 3 of the `xdg-shell` protocol. Mado negotiates server-side decorations and draws a client-side frame when appropriate.

The compositor determines placement and scaling. Fractional scale, cursor constraints, relative motion, activation, gestures, and tablet events depend on the protocols it advertises. Mado supports relative pointer events while the surface has pointer focus. Wayland also exposes regular clipboard data and the optional primary selection.

## Linux worker-thread loop

Construct `LinuxThreadEventLoop` and its `LinuxThreadApplicationHandler` on the owning thread. The handler and its `LinuxThreadWindow` values stay on that thread. An ``EventLoopProxy`` can be used to wake the loop from another thread.

```swift
import Foundation
import Mado

final class WorkerApp: LinuxThreadApplicationHandler {
    func canCreateSurfaces(_ loop: LinuxThreadActiveEventLoop) {
        do {
            _ = try loop.createWindow(WindowAttributes(title: "Worker window"))
        } catch {
            print(error)
            loop.exit()
        }
    }

    func windowEvent(_ loop: LinuxThreadActiveEventLoop, windowID: WindowID, event: WindowEvent) {
        if event == .closeRequested { loop.exit() }
    }
}

let finished = DispatchSemaphore(value: 0)
Thread.detachNewThread {
    defer { finished.signal() }
    do {
        try LinuxThreadEventLoop(linuxBackend: .x11).runApp(WorkerApp())
    } catch {
        print(error)
    }
}
finished.wait()
```

Pass `.wayland` to choose Wayland. The example uses a semaphore to keep a standalone executable alive. An application with an existing main loop can keep it running while the worker handles its own events.
