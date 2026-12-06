# Desktop backends

Configure platform-specific windows on macOS, Windows, X11, and Wayland.

## macOS (AppKit)

See <doc:AppKitParity> for the reference revision, coverage, and remaining differences.

Use `EventLoop(appKit:)` for activation and menu options and `WindowAttributes.appKit` for title-bar, shadow and tabbing settings. `setAppKitSizeLimits(minimum:maximum:)` updates content constraints on a live window.

Implement `ApplicationHandler.appKitSurfaceSizeForScaleChange` to choose a physical drawable size when AppKit reports the initial scale or a new scale. Return `nil` to keep the suggestion. Mado reports the effective size after applying the request; an active fullscreen mode or transition keeps control of the geometry. The existing scale event remains available to all handlers.

Read geometry in backing pixels with `appKitOuterSize()`, `appKitSurfacePosition()`, and `appKitSafeArea()`. `setAppKitSurfaceResizeIncrements(_:)` applies a grid only during interactive resize. The AppKit window extensions also expose appearance overrides, window level, focus, attention, and tab navigation.

Set `WindowAttributes.appKit.role` to create a popup or dialog owned by a live window in the same event-loop session. Non-modal child positions are relative to the parent content area. AppKit positions modal dialogs as sheets. Closing the parent destroys its owned windows. Use `AppKitPositioner` for anchor/gravity placement with optional flip, slide and resize on each axis. Set `popupGrabsKeyboard` to request key-window status rather than a non-activating panel.

`Window.appKitDisplays()` enumerates display modes, including the current mode when available. Pass a mode to `setAppKitExclusiveFullscreen(_:)` on a visible, non-minimized window outside system fullscreen. Passing `nil` exits exclusive mode. This changes the real display configuration; use `setFullscreen(_:)` if a system fullscreen Space is sufficient.

Use `setAppKitSimpleFullscreen(_:)` to fill the window's screen without switching Spaces or changing the display mode. The menu bar and Dock auto-hide, and the previous window geometry and presentation options are restored on exit, hide, or close. Only one Mado window may own this mode at a time because presentation options are application-wide. Exit the current fullscreen mode before switching. `isAppKitSimpleFullscreen` distinguishes this mode from other fullscreen modes.

Use `setCustomCursor(_:hotspot:)`, `setCursorPosition(_:)`, `setCursorGrab(_:)`, and `setCursorHitTest(_:)` for pointer control. AppKit supports a locked cursor on the key window, not a cursor confined to a rectangle. Pointer capture is released when the window loses focus. `dragWindow()` starts a native window move while the left mouse button is held.

Incoming AppKit drags emit enter, move, leave, and drop events. Call `setAppKitDropFormats(_:)` to accept additional pasteboard types and `resolveAppKitDragAction(_:action:)` to select an offered action for the next update. File URL drops still emit `filesDropped`. Call `startAppKitDrag(_:actions:image:)` while a surface mouse button is held, and handle `appKitOutgoingDragFinished` to distinguish a completed action from cancellation.

`ActiveEventLoop` also exposes `setAppKitClipboardItems(_:)`, `appKitClipboardFormats()`, and `readAppKitClipboardItems(formats:)` for typed clipboard data. These operations use the system pasteboard.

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
