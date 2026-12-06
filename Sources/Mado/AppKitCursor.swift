#if os(macOS)
import AppKit
import CoreGraphics

@MainActor
final class AppKitCursorControl {
    // Core Graphics mouse association is not per-window.
    private static var grabOwner: AppKitCursorControl?
    private let associate: (Bool) -> CGError
    var customCursor: NSCursor?
    private var mouseDown: NSEvent?

    init(associate: @escaping (Bool) -> CGError = { CGAssociateMouseAndMouseCursorPosition($0 ? 1 : 0) }) {
        self.associate = associate
    }

    func setGrab(_ mode: CursorGrabMode, isKey: Bool) throws {
        switch mode {
        case .none:
            guard Self.grabOwner === self else { return }
            try Self.check(associate(true), "CGAssociateMouseAndMouseCursorPosition")
            Self.grabOwner = nil
        case .confined:
            throw MadoError.operationUnavailable("Confined cursor on AppKit")
        case .locked:
            guard isKey else { throw MadoError.operationUnavailable("Cursor lock requires the key window") }
            if Self.grabOwner === self { return }
            guard Self.grabOwner == nil else {
                throw MadoError.operationUnavailable("Another AppKit window owns the cursor lock")
            }
            try Self.check(associate(false), "CGAssociateMouseAndMouseCursorPosition")
            Self.grabOwner = self
        }
    }

    func releaseGrab() {
        do { try setGrab(.none, isKey: false) }
        catch { NSLog("Mado could not restore cursor association: %@", error.localizedDescription) }
    }

    func noteMouseDown(_ event: NSEvent) { mouseDown = event }
    func clearMouseDown() { mouseDown = nil }

    func dragWindow(_ window: NSWindow) throws {
        guard let event = mouseDown, event.type == .leftMouseDown, event.window === window,
              NSEvent.pressedMouseButtons & 1 != 0 else {
            throw MadoError.operationUnavailable("Window drag requires a left mouse press on this window")
        }
        clearMouseDown()
        window.performDrag(with: event)
    }

    static func makeCursor(_ image: WindowImage, hotspot: PhysicalPosition) throws -> NSCursor {
        guard hotspot.x >= 0, hotspot.y >= 0, UInt32(hotspot.x) < image.size.width,
              UInt32(hotspot.y) < image.size.height else {
            throw MadoError.operationUnavailable("Cursor hotspot is outside the image")
        }
        let width = Int(image.size.width), height = Int(image.size.height)
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                            isPlanar: false, colorSpaceName: .deviceRGB,
                                            bitmapFormat: .alphaNonpremultiplied, bytesPerRow: width * 4,
                                            bitsPerPixel: 32), let pixels = bitmap.bitmapData else {
            throw MadoError.operationUnavailable("Cannot allocate AppKit cursor image")
        }
        image.rgba.withUnsafeBufferPointer { source in
            if let bytes = source.baseAddress { pixels.update(from: bytes, count: source.count) }
        }
        let native = NSImage(size: NSSize(width: width, height: height))
        native.addRepresentation(bitmap)
        return NSCursor(image: native, hotSpot: NSPoint(x: Int(hotspot.x), y: Int(hotspot.y)))
    }

    static func quartzPoint(_ appKitPoint: NSPoint, desktopTop: CGFloat) -> CGPoint {
        CGPoint(x: appKitPoint.x, y: desktopTop - appKitPoint.y)
    }

    static func check(_ result: CGError, _ operation: String) throws {
        guard result == .success else {
            throw MadoError.systemCall(operation, code: UInt32(bitPattern: result.rawValue))
        }
    }
}

@MainActor
public extension Window {
    /// Shows or hides the cursor inside this window without discarding its current shape.
    func setAppKitCursorVisible(_ visible: Bool) throws {
        guard let owner = native as? AppKitWindow, owner.alive else { throw MadoError.eventLoopInactive }
        owner.view.setCursorVisible(visible)
    }

    /// Locks the pointer to its current position or restores mouse-to-pointer movement. AppKit does not confine the pointer to a rectangle.
    func setCursorGrab(_ mode: CursorGrabMode) throws {
        let backend = try liveAppKitCursorWindow()
        if case .locked = mode, backend.window.ignoresMouseEvents {
            throw MadoError.operationUnavailable("Cursor lock requires mouse hit testing")
        }
        try backend.view.cursorControl.setGrab(mode, isKey: backend.window.isKeyWindow)
    }

    /// Warps the pointer to physical pixels from the top left of the content surface.
    /// Does not implicitly release a cursor lock.
    func setCursorPosition(_ position: PhysicalPosition) throws {
        let backend = try liveAppKitCursorWindow()
        guard let primary = NSScreen.screens.first, backend.window.screen != nil else {
            throw MadoError.displayUnavailable
        }
        let pixels = NSPoint(x: Int(position.x), y: Int(position.y))
        let contentPoint = backend.view.convertFromBacking(pixels)
        let windowPoint = backend.view.convert(contentPoint, to: nil)
        let screenPoint = backend.window.convertPoint(toScreen: windowPoint)
        let quartz = AppKitCursorControl.quartzPoint(screenPoint, desktopTop: primary.frame.maxY)
        try AppKitCursorControl.check(CGWarpMouseCursorPosition(quartz), "CGWarpMouseCursorPosition")
    }

    /// Allows or disallows pointer hits on the native window.
    func setCursorHitTest(_ enabled: Bool) throws {
        let backend = try liveAppKitCursorWindow()
        if !enabled {
            try backend.view.cursorControl.setGrab(.none, isKey: false)
            backend.view.cursorControl.clearMouseDown()
        }
        backend.window.ignoresMouseEvents = !enabled
    }

    /// Installs an RGBA cursor with a top-left relative hotspot in image pixels.
    func setCustomCursor(_ image: WindowImage, hotspot: PhysicalPosition) throws {
        let backend = try liveAppKitCursorWindow()
        backend.view.cursorControl.customCursor = try AppKitCursorControl.makeCursor(image, hotspot: hotspot)
        backend.window.invalidateCursorRects(for: backend.view)
    }

    /// Starts a system move during a left-button press on the surface, even on a borderless window.
    func dragWindow() throws {
        let backend = try liveAppKitCursorWindow()
        try backend.view.cursorControl.dragWindow(backend.window)
    }

    private func liveAppKitCursorWindow() throws -> AppKitWindow {
        guard let backend = native as? AppKitWindow, backend.alive else { throw MadoError.eventLoopInactive }
        return backend
    }
}
#endif
