#if os(WASI)
import CWeb
import Foundation

@MainActor
final class WebEventLoop: HostedNativeEventLoop {
    static var current: WebEventLoop?
    private var session: EventLoopSession?
    private var windows: [UInt32: WebWindow] = [:]
    private var clipboardRequests: [UInt32: ClipboardReply] = [:]
    private static var nextID: UInt32 = 0

    var proxy: EventLoopProxy { EventLoopProxy { webWake() } }

    func begin() throws { Self.current = self }

    func end() {
        webSchedule(-1)
        clipboardRequests.removeAll()
        session = nil
        Self.current = nil
    }

    func attach(_ session: EventLoopSession) { self.session = session }

    func scheduleStep(after delay: Duration?) {
        guard let delay else { webSchedule(-1); return }
        let parts = delay.components
        webSchedule(Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15)
    }

    func step() { session?.stepFromHost(self) }
    func wait(timeout: Duration?) throws {}
    func pumpEvents() -> Bool { true }
    func takeWakeUp() -> Bool { webTakeWake() != 0 }

    func createWindow(_ attributes: WindowAttributes, events: @escaping (WindowEvent) -> Void) throws -> any NativeWindow {
        let id = Self.identifier()
        let window = WebWindow(id: id, attributes: attributes, events: events) { [weak self] in
            self?.windows.removeValue(forKey: id)
        }
        windows[id] = window
        window.open(attributes)
        return window
    }

    func availableMonitors() -> [Monitor] {
        let scale = webScreen(0)
        let size = LogicalSize(width: webScreen(1), height: webScreen(2)).physical(at: scale)
        return [Monitor(name: "Browser screen", position: PhysicalPosition(x: 0, y: 0), size: size,
                        scaleFactor: scale, refreshRateMillihertz: nil, isPrimary: true)]
    }

    func setClipboardText(_ text: String) throws {
        let accepted = Array(text.utf8).withUnsafeBufferPointer { webClipboardWrite($0.baseAddress, $0.count) }
        if accepted == 0 { throw MadoError.operationUnavailable("Browser clipboard write") }
    }

    func requestClipboardText(_ reply: @escaping ClipboardReply) {
        let id = Self.identifier()
        clipboardRequests[id] = reply
        webClipboardRead(id)
    }

    func clipboardReply(_ id: UInt32, status: Int32, text: String) {
        guard let reply = clipboardRequests.removeValue(forKey: id) else { return }
        if status > 0 {
            reply(.success(text))
        } else if status == 0 {
            reply(.success(nil))
        } else {
            reply(.failure(.operationUnavailable("Browser clipboard read")))
        }
        webSchedule(0)
    }

    func window(_ id: UInt32) -> WebWindow? { windows[id] }

    private static func identifier() -> UInt32 {
        nextID &+= 1
        return nextID
    }
}

@_expose(wasm, "mado_step") @_cdecl("mado_step")
public func madoWebStep() {
    MainActor.assumeIsolated { WebEventLoop.current?.step() }
}

@_expose(wasm, "mado_alloc") @_cdecl("mado_alloc")
public func madoWebAllocate(_ count: Int32) -> UnsafeMutablePointer<UInt8>? {
    guard count > 0 else { return nil }
    return .allocate(capacity: Int(count))
}

@_expose(wasm, "mado_free") @_cdecl("mado_free")
public func madoWebFree(_ address: UnsafeMutablePointer<UInt8>?) { address?.deallocate() }

@_expose(wasm, "mado_event") @_cdecl("mado_event")
public func madoWebEvent(_ id: UInt32, _ kind: Int32, _ a: Int32, _ b: Int32, _ c: Int32, _ d: Int32,
                         _ x: Double, _ y: Double) {
    MainActor.assumeIsolated { WebEventLoop.current?.window(id)?.handle(kind, a, b, c, d, x, y) }
}

@_expose(wasm, "mado_key") @_cdecl("mado_key")
public func madoWebKey(_ id: UInt32, _ keyCode: UInt32, _ flags: UInt32, _ mods: UInt32,
                       _ address: UnsafePointer<UInt8>?, _ count: Int32) {
    let fields = webString(address, count).split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
    MainActor.assumeIsolated { WebEventLoop.current?.window(id)?.handleKey(keyCode, flags, mods, fields) }
}

@_expose(wasm, "mado_files") @_cdecl("mado_files")
public func madoWebFiles(_ id: UInt32, _ address: UnsafePointer<UInt8>?, _ count: Int32) {
    guard let address, count > 0 else { return }
    let data = Data(bytes: address, count: Int(count))
    guard let names = try? JSONDecoder().decode([String].self, from: data), !names.isEmpty else { return }
    MainActor.assumeIsolated { WebEventLoop.current?.window(id)?.filesDropped(names) }
}

@_expose(wasm, "mado_text_event") @_cdecl("mado_text_event")
public func madoWebTextEvent(_ id: UInt32, _ kind: Int32, _ address: UnsafePointer<UInt8>?, _ count: Int32) {
    let text = webString(address, count)
    MainActor.assumeIsolated { WebEventLoop.current?.window(id)?.handleText(kind, text) }
}

@_expose(wasm, "mado_clipboard_reply") @_cdecl("mado_clipboard_reply")
public func madoWebClipboardReply(_ id: UInt32, _ status: Int32, _ address: UnsafePointer<UInt8>?, _ count: Int32) {
    let text = webString(address, count)
    MainActor.assumeIsolated { WebEventLoop.current?.clipboardReply(id, status: status, text: text) }
}

private func webString(_ address: UnsafePointer<UInt8>?, _ count: Int32) -> String {
    guard let address, count > 0 else { return "" }
    return String(decoding: UnsafeBufferPointer(start: address, count: Int(count)), as: UTF8.self)
}
#endif
