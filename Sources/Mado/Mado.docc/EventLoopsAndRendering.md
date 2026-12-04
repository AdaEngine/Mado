# Event loops and rendering

Schedule redraws, manage surface lifetimes, and hand native surfaces to a renderer.

## Drive an event loop

Use the main-actor ``EventLoop`` with a handler that conforms to ``ApplicationHandler``. An ``ActiveEventLoop`` is available inside callbacks. Use it to create windows, set the current control flow, and exit. On Windows and Linux, `runAppOnDemand` can start another session after one returns. If your application already has a loop, use `startPumping`, `pumpEvents(timeout:)`, and `stopPumping`.

The default control flow is `.wait`, which sleeps until an event arrives. Use `.waitUntil` to schedule a deadline or `.poll` when you want continuous iterations. A different thread can wake a waiting loop through ``EventLoopProxy/wakeUp()``. Wake-ups can be coalesced, so keep work produced by another thread in a thread-safe queue.

Check the `WindowID` supplied to `windowEvent` when your app has multiple windows. Handle `.closeRequested` by destroying the selected window or exiting the session, according to your application's behavior. Release host-managed rendering resources when the corresponding surface becomes unavailable. On Android this can happen while the application process stays alive.

## Present frames

Call ``Window/requestRedraw()`` when your content changes. Render on `.redrawRequested` and update your render target on `.surfaceResized`. Read ``Window/surfaceSize`` in physical pixels. Use ``Window/scaleFactor`` to convert between your layout coordinates and the render target, and refresh those conversions on `.scaleFactorChanged`.

On Wayland, attach and commit a buffer to display content. Call `window.prePresentNotify()` before submitting a frame so the compositor's frame callback can pace redraws. Handle redraw requests even if the configured surface size stays the same.

## Use native handles

The value returned by ``Window/nativeHandle`` is borrowed from Mado. Keep its use within the lifetime of the window or surface.

| Backend | Native handle |
|---|---|
| Windows | HWND |
| X11 | `Display*` and an X11 window ID |
| Wayland | `wl_display` and `wl_surface` |
| Android | `ANativeWindow` while the surface is available |
| Web | Canvas ID resolved through the JavaScript host |

For Android, acquire the current handle after `canCreateSurfaces` and stop using it on `destroySurfaces`. On the web, retrieve the canvas from the `startMado` host using `canvas(id)`.

On Windows and Linux, a separate thread can own its own loop and windows. See <doc:DesktopBackends>.
