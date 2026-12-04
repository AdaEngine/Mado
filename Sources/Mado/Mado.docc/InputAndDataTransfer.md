# Input and data transfer

Handle keyboard shortcuts, text composition, tablet input, clipboard data, and drag and drop.

## Keyboard input and text composition

Use ``KeyEvent/physicalKey`` for layout-independent shortcuts and ``KeyEvent/logicalKey`` for shortcuts defined by the active layout. Use `.textInput` and IME commits to insert text into an editor. A key press may change an ongoing composition without inserting text.

Call `window.setIMEEnabled(true)` to enable IME and `setIMECursorArea(position:size:)` to mark the caret or selection in surface-relative physical pixels. Process `.ime(.preedit(...))` as temporary composition and `.ime(.commit(...))` as final text. Preedit cursor ranges use UTF-8 byte offsets.

On Wayland and Android, send your current editor context through `setIMESurroundingText(_:selection:)`. The selection uses UTF-8 byte offsets in the supplied text. For `.ime(.deleteSurrounding(...))`, delete the requested bytes immediately before and after the selection. Publish refreshed surrounding text and selection after editing.

X11 uses the locale and XIM selected by `XMODIFIERS`. Preedit callbacks depend on the input method. Wayland uses text-input v3 or v1 when advertised by the compositor. On Android, enabling IME also requests the system keyboard.

## Pointer and tablet input

Use ``WindowEvent`` for input routed to a window. On Windows and X11, `listenToDevices` also enables raw device events. On Wayland, the relative-pointer protocol supplies unaccelerated movement for surfaces with pointer focus.

The `.pen` event carries tool position, pressure, and tilt when available. On Linux, `PenEvent.details` adds information advertised by the backend, such as the tool kind, serial, distance, or rotation. `.tabletToolButton`, `.tabletToolWheel`, and `.tabletPad` deliver separate tool or pad input. X11 capabilities depend on the device's XInput2 classes. Wayland can also deliver pad mode, ring, strip, and dial events when supported.

## Clipboard

Use the common text API inside an application handler. Reads complete through a callback. A successful `nil` result means the clipboard has no text.

```swift
try eventLoop.setClipboardText("Hello from Mado")
try eventLoop.requestClipboardText { result in
    switch result {
    case .success(let text):
        print(text ?? "No text in the clipboard")
    case .failure(let error):
        print(error.localizedDescription)
    }
}
```

On Linux, use `setLinuxClipboard`, `requestLinuxClipboardFormats`, and `requestLinuxClipboardData` to transfer MIME-typed bytes. Pass `selection: .primary` for the primary selection. On Wayland it requires the primary-selection protocol, and publishing a selection requires a user-input serial. Set the clipboard in response to a keyboard, pointer, or touch event.

On X11, the publishing application serves clipboard requests while its event loop runs. A clipboard manager can retain the data after the application exits. Mado handles large X11 selections through incremental transfers.

On Windows, use `setWindowsClipboard`, `windowsClipboardFormats`, and `readWindowsClipboard` for registered formats and representations such as HTML, PNG, DIB, and file lists.

## Drag and drop

The `.filesDropped` event carries local paths on desktop platforms, paths to cache copies on Android, and file names on the web. For browser file contents, use `droppedFiles(id)` on the JavaScript host.

### Linux

Configure `WindowAttributes.linux.dropFormats` and `dropAction` for a fixed drop policy. For a policy that varies by cursor position and the advertised formats, install a handler with `setLinuxDropHandler`. Return a `LinuxDropDecision` with the formats to receive and supported actions, or return `nil` to reject the offer.

Use `requestLinuxDragData` with the offer ID and an advertised MIME type to preview data during a drag. Use `.linuxDragDropped` to consume the selected formats in `LinuxDrop.items` and inspect the completed action.

Call `startLinuxDrag` in response to a pointer press. Wayland also accepts touch-down gestures. Use `LinuxTransferItem.files` for local file URLs, or `LinuxDragPayload` to supply data when another application requests it. Pass a `LinuxDragIcon` for a custom image and call `cancelLinuxDrag` to cancel an active outgoing drag. Treat a completed `.move` as confirmation that the receiving application accepted the transfer.

Both backends support copy and move. X11 also supports links. On Wayland, prefer `.ask` and include `.copy` or `.move` to let the user choose after a drop. Handle `.linuxDragActionRequested` and call `resolveLinuxDragAction` with their choice. Passing `nil` or letting the 30-second deadline expire rejects the drop.

### Windows

Use `startWindowsDrag` to run an outgoing OLE drag and obtain its result. For incoming drags, use `setWindowsDropPolicy` to select an action and formats. Mado accepts file copies by default. Perform any work required to accept a move in the synchronous drop receiver before Windows receives confirmation.

For files without on-disk paths, use `WindowsTransferItem.virtualFiles`. The receiver can select `.fileDescriptors` and the relevant `.fileContents(index:)` formats. Mado reads OLE memory or streams and delivers the selected bytes in `WindowsDrop`.
