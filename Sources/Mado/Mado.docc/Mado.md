# ``Mado``

Create windows and surfaces, receive native input, and drive application event loops in Swift.

## Overview

Mado is a windowing library modeled on winit. It supports Windows, X11, Wayland, Android, and browsers through WebAssembly. Use a native surface handle to connect a renderer, then process window and input events through an application handler. Platform-specific APIs cover worker-thread event loops, display modes, IME, and data transfer.

## Topics

### Learn Mado

- <doc:GettingStarted>
- <doc:EventLoopsAndRendering>
- <doc:DesktopBackends>
- <doc:InputAndDataTransfer>
- <doc:AndroidAndWebAssembly>

### Application lifecycle

- ``ApplicationHandler``
- ``EventLoop``
- ``ActiveEventLoop``
- ``EventLoopProxy``
- ``ControlFlow``
- ``StartCause``
- ``MadoError``

### Windows and rendering

- ``Window``
- ``WindowID``
- ``WindowAttributes``
- ``NativeWindowHandle``
- ``SurfaceSize``
- ``PhysicalSize``
- ``LogicalSize``
- ``Monitor``

### Input

- ``WindowEvent``
- ``KeyEvent``
- ``IMEEvent``
- ``TouchEvent``
- ``PenEvent``
- ``DeviceEvent``
