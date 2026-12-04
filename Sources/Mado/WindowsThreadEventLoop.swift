#if os(Windows)
import Foundation
import WinSDK

/// Callbacks run synchronously on the thread that owns the Win32 loop and its windows.
public protocol WindowsThreadApplicationHandler: AnyObject {
    func newEvents(_ loop: WindowsThreadActiveEventLoop, cause: StartCause)
    func canCreateSurfaces(_ loop: WindowsThreadActiveEventLoop)
    func windowEvent(_ loop: WindowsThreadActiveEventLoop, windowID: WindowID, event: WindowEvent)
    func deviceEvent(_ loop: WindowsThreadActiveEventLoop, deviceID: DeviceID, event: DeviceEvent)
    func proxyWakeUp(_ loop: WindowsThreadActiveEventLoop)
    func aboutToWait(_ loop: WindowsThreadActiveEventLoop)
    func exiting(_ loop: WindowsThreadActiveEventLoop)
}

public extension WindowsThreadApplicationHandler {
    func newEvents(_ loop: WindowsThreadActiveEventLoop, cause: StartCause) {}
    func deviceEvent(_ loop: WindowsThreadActiveEventLoop, deviceID: DeviceID, event: DeviceEvent) {}
    func proxyWakeUp(_ loop: WindowsThreadActiveEventLoop) {}
    func aboutToWait(_ loop: WindowsThreadActiveEventLoop) {}
    func exiting(_ loop: WindowsThreadActiveEventLoop) {}
}

/// A synchronous Win32 event loop owned by the thread that constructs it.
/// The loop, handler, and windows are thread-confined. Use a proxy to wake it from another thread.
public final class WindowsThreadEventLoop {
    public struct Options {
        public var dpiAware = true
        public var messageHook: ((WindowsMessage) -> Bool)?
        public init() {}
    }

    private let owner = GetCurrentThreadId()
    private let backend: Win32EventLoop
    private var session: WindowsThreadSession?
    private var stepping = false
    private var initialFlow: ControlFlow = .wait

    public var controlFlow: ControlFlow {
        get { check(); return initialFlow }
        set { check(); initialFlow = newValue }
    }

    public init(options: Options = Options()) throws {
        backend = try Win32EventLoop(dpiAware: options.dpiAware, messageHook: options.messageHook)
    }

    deinit {
        if let session {
            check()
            session.finish()
        }
    }

    public func createProxy() -> EventLoopProxy { check(); return backend.proxy }

    /// Runs on the caller's existing thread until the handler exits.
    public func runApp(_ handler: any WindowsThreadApplicationHandler) throws {
        try startPumping(handler)
        defer { stopPumping() }
        while try pumpEvents(timeout: nil) {}
    }

    public func startPumping(_ handler: any WindowsThreadApplicationHandler) throws {
        check()
        guard session == nil, !stepping else { throw MadoError.eventLoopAlreadyRunning }
        try backend.begin()
        session = WindowsThreadSession(backend: backend, handler: handler, owner: owner, flow: initialFlow)
    }

    /// Dispatches a bounded batch and returns false once the handler exits.
    @discardableResult
    public func pumpEvents(timeout: Duration? = .zero) throws -> Bool {
        check()
        guard !stepping else { throw MadoError.eventLoopAlreadyRunning }
        guard let session else { throw MadoError.eventLoopInactive }
        stepping = true
        defer { stepping = false }
        do {
            let delay = session.delay(limitedBy: timeout)
            if delay != .zero { try backend.wait(timeout: delay) }
            if session.step() { return true }
            self.session = nil
            session.finish()
            return false
        } catch {
            self.session = nil
            session.finish()
            throw error
        }
    }

    public func stopPumping() {
        check()
        guard let session else { return }
        if stepping { session.active.exit(); return }
        self.session = nil
        session.finish()
    }

    private func check() { precondition(GetCurrentThreadId() == owner, "Use this event loop on its owning thread") }
}

public final class WindowsThreadActiveEventLoop {
    fileprivate enum Pending {
        case window(WindowID, WindowEvent)
        case device(DeviceID, DeviceEvent)
    }

    private let backend: Win32EventLoop
    private let owner: DWORD
    private var accepting = true
    fileprivate var windows: [WindowID: WindowsThreadWindow] = [:]
    fileprivate var events: [Pending] = []
    fileprivate var redraws: Set<WindowID> = []
    fileprivate var exiting = false
    private var flow: ControlFlow

    public var controlFlow: ControlFlow {
        get { check(); return flow }
        set { check(); flow = newValue }
    }
    public var isExiting: Bool { check(); return exiting }

    fileprivate init(backend: Win32EventLoop, owner: DWORD, flow: ControlFlow) {
        self.backend = backend
        self.owner = owner
        self.flow = flow
    }

    public func createWindow(_ attributes: WindowAttributes = WindowAttributes()) throws -> WindowsThreadWindow {
        try requireActive()
        let id = WindowID()
        let window = try backend.makeWindow(attributes) { [weak self] event in
            guard let self, self.accepting else { return }
            if event == .redrawRequested && !redraws.insert(id).inserted { return }
            events.append(.window(id, event))
        }
        let handle = WindowsThreadWindow(id: id, owner: owner, window: window)
        windows[id] = handle
        return handle
    }

    public func createProxy() -> EventLoopProxy { check(); return backend.proxy }
    public func exit() { check(); exiting = true }
    public func availableMonitors() -> [Monitor] { check(); return accepting ? backend.availableMonitors() : [] }
    public func primaryMonitor() -> Monitor? { availableMonitors().first(where: \.isPrimary) }

    public func listenToDevices(_ policy: DeviceEventPolicy) throws {
        try requireActive()
        try backend.listenToDevices(policy) { [weak self] id, event in
            self?.events.append(.device(id, event))
        }
    }

    public func setClipboardText(_ text: String) throws {
        try requireActive()
        guard !text.utf8.contains(0) else { throw MadoError.clipboardContainsNull }
        guard text.utf8.count <= clipboardByteLimit else { throw MadoError.clipboardTextTooLarge }
        try backend.setClipboardText(text)
    }

    public func clipboardText() throws -> String? { try requireActive(); return try backend.clipboardText() }
    public func setWindowsClipboard(_ items: [WindowsTransferItem]) throws {
        try requireActive()
        try backend.setClipboardItems(items)
    }
    public func windowsClipboardFormats() throws -> [WindowsTransferFormat] {
        try requireActive()
        return try backend.clipboardFormats()
    }
    public func readWindowsClipboard(_ format: WindowsTransferFormat) throws -> Data? {
        try requireActive()
        return try backend.clipboardItem(format)
    }
    public func startWindowsDrag(_ items: [WindowsTransferItem], actions: WindowsDragActions = .copy) throws -> WindowsDragResult {
        try requireActive()
        return try backend.startDrag(items, actions: actions)
    }

    fileprivate func close() {
        accepting = false
        exiting = true
        for window in windows.values { window.destroy() }
        windows.removeAll()
        events.removeAll()
        redraws.removeAll()
    }

    private func requireActive() throws {
        check()
        guard accepting && !exiting else { throw MadoError.eventLoopInactive }
    }

    private func check() { precondition(GetCurrentThreadId() == owner, "Use this event loop on its owning thread") }
}

private final class WindowsThreadSession {
    let active: WindowsThreadActiveEventLoop
    private let backend: Win32EventLoop
    private let handler: any WindowsThreadApplicationHandler
    private var waitingSince: ContinuousClock.Instant?
    private var priorFlow: ControlFlow = .wait

    init(backend: Win32EventLoop, handler: any WindowsThreadApplicationHandler, owner: DWORD, flow: ControlFlow) {
        self.backend = backend
        self.handler = handler
        active = WindowsThreadActiveEventLoop(backend: backend, owner: owner, flow: flow)
    }

    func delay(limitedBy timeout: Duration?) -> Duration? {
        guard waitingSince != nil, !active.exiting, active.events.isEmpty else { return .zero }
        switch active.controlFlow {
        case .poll: return .zero
        case .wait: return timeout
        case .waitUntil(let deadline):
            let delay = max(.zero, ContinuousClock.now.duration(to: deadline))
            return timeout.map { min($0, delay) } ?? delay
        }
    }

    func step() -> Bool {
        guard !active.exiting else { return false }
        let cause = nextCause()
        handler.newEvents(active, cause: cause)
        if cause == .`init` && !active.exiting { handler.canCreateSurfaces(active) }
        if !active.exiting && !backend.pumpEvents() { active.exit() }
        if !active.exiting && backend.takeWakeUp() { handler.proxyWakeUp(active) }
        let batch = active.events
        active.events.removeAll()
        for event in batch {
            guard !active.exiting else { break }
            switch event {
            case .window(let id, let event):
                if event == .destroyed { active.windows.removeValue(forKey: id) }
                if event == .redrawRequested { active.redraws.remove(id) }
                handler.windowEvent(active, windowID: id, event: event)
            case .device(let id, let event): handler.deviceEvent(active, deviceID: id, event: event)
            }
        }
        guard !active.exiting else { return false }
        handler.aboutToWait(active)
        waitingSince = .now
        priorFlow = active.controlFlow
        return !active.exiting
    }

    func finish() {
        active.close()
        handler.exiting(active)
        backend.end()
    }

    private func nextCause() -> StartCause {
        guard let start = waitingSince else { return .`init` }
        switch priorFlow {
        case .poll: return .poll
        case .wait: return .waitCancelled(start: start, requestedResume: nil)
        case .waitUntil(let deadline) where ContinuousClock.now >= deadline:
            return .resumeTimeReached(start: start, requestedResume: deadline)
        case .waitUntil(let deadline): return .waitCancelled(start: start, requestedResume: deadline)
        }
    }
}
#endif
