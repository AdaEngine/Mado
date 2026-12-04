#if os(Linux)
import Foundation
import Glibc

/// Callbacks run synchronously on the thread that owns the display connection.
public protocol LinuxThreadApplicationHandler: AnyObject {
    func newEvents(_ loop: LinuxThreadActiveEventLoop, cause: StartCause)
    func canCreateSurfaces(_ loop: LinuxThreadActiveEventLoop)
    func destroySurfaces(_ loop: LinuxThreadActiveEventLoop)
    func resumed(_ loop: LinuxThreadActiveEventLoop)
    func windowEvent(_ loop: LinuxThreadActiveEventLoop, windowID: WindowID, event: WindowEvent)
    func deviceEvent(_ loop: LinuxThreadActiveEventLoop, deviceID: DeviceID, event: DeviceEvent)
    func proxyWakeUp(_ loop: LinuxThreadActiveEventLoop)
    func aboutToWait(_ loop: LinuxThreadActiveEventLoop)
    func exiting(_ loop: LinuxThreadActiveEventLoop)
}

public extension LinuxThreadApplicationHandler {
    func newEvents(_ loop: LinuxThreadActiveEventLoop, cause: StartCause) {}
    func destroySurfaces(_ loop: LinuxThreadActiveEventLoop) {}
    func resumed(_ loop: LinuxThreadActiveEventLoop) {}
    func deviceEvent(_ loop: LinuxThreadActiveEventLoop, deviceID: DeviceID, event: DeviceEvent) {}
    func proxyWakeUp(_ loop: LinuxThreadActiveEventLoop) {}
    func aboutToWait(_ loop: LinuxThreadActiveEventLoop) {}
    func exiting(_ loop: LinuxThreadActiveEventLoop) {}
}

struct LinuxLoopThread {
    private let id = pthread_self()

    func check() { precondition(pthread_equal(id, pthread_self()) != 0, "Use this object on its owning Linux event-loop thread") }
}

/// Create and use the loop on the same thread, including a worker created by the application.
/// Use `EventLoopProxy` to wake it from another thread.
public final class LinuxThreadEventLoop {
    private let owner = LinuxLoopThread()
    private let backend: any LinuxTransferBackend
    private var session: LinuxThreadSession?
    private var stepping = false
    private var initialFlow: ControlFlow = .wait

    public init(linuxBackend: LinuxBackend = .automatic) throws {
        backend = try makeLinuxBackend(linuxBackend)
    }

    deinit {
        if let session {
            owner.check()
            session.finish()
        }
    }

    public var controlFlow: ControlFlow {
        get { owner.check(); return initialFlow }
        set { owner.check(); initialFlow = newValue }
    }

    public func createProxy() -> EventLoopProxy { owner.check(); return backend.proxy }

    public func runApp(_ handler: any LinuxThreadApplicationHandler) throws {
        try startPumping(handler)
        defer { stopPumping() }
        while try pumpEvents(timeout: nil) {}
    }

    public func runAppOnDemand(_ handler: any LinuxThreadApplicationHandler) throws { try runApp(handler) }

    public func startPumping(_ handler: any LinuxThreadApplicationHandler) throws {
        owner.check()
        guard session == nil, !stepping else { throw MadoError.eventLoopAlreadyRunning }
        try backend.begin()
        session = LinuxThreadSession(backend: backend, handler: handler, owner: owner, flow: initialFlow)
    }

    /// Dispatches a bounded batch and returns false once the handler exits.
    @discardableResult
    public func pumpEvents(timeout: Duration? = .zero) throws -> Bool {
        owner.check()
        guard !stepping else { throw MadoError.eventLoopAlreadyRunning }
        guard let session else { throw MadoError.eventLoopInactive }
        stepping = true
        defer { stepping = false }
        do {
            let delay = session.delay(limitedBy: timeout)
            if delay != .zero { try backend.wait(timeout: delay) }
            if session.step() { return true }
        } catch {
            stopSession(session)
            throw error
        }
        stopSession(session)
        return false
    }

    public func stopPumping() {
        owner.check()
        guard let session else { return }
        if stepping { session.active.exit(); return }
        stepping = true
        defer { stepping = false }
        stopSession(session)
    }

    private func stopSession(_ session: LinuxThreadSession) {
        self.session = nil
        session.finish()
    }
}

public final class LinuxThreadActiveEventLoop {
    fileprivate enum Pending {
        case window(WindowID, WindowEvent)
        case device(DeviceID, DeviceEvent)
    }

    private let backend: any LinuxTransferBackend
    private let owner: LinuxLoopThread
    private var accepting = true
    fileprivate var windows: [WindowID: LinuxThreadWindow] = [:]
    fileprivate var events: [Pending] = []
    fileprivate var callbacks: [() -> Void] = []
    fileprivate var redraws: Set<WindowID> = []
    fileprivate var exiting = false
    private var flow: ControlFlow

    fileprivate init(backend: any LinuxTransferBackend, owner: LinuxLoopThread, flow: ControlFlow) {
        self.backend = backend
        self.owner = owner
        self.flow = flow
    }

    public var controlFlow: ControlFlow {
        get { owner.check(); return flow }
        set { owner.check(); flow = newValue }
    }
    public var isExiting: Bool { owner.check(); return exiting }

    public func createWindow(_ attributes: WindowAttributes = WindowAttributes()) throws -> LinuxThreadWindow {
        try requireActive()
        let parent: (any LinuxWindowControls)?
        if let role = attributes.linux.waylandRole {
            guard let window = windows[role.parent], window.native.nativeHandle != nil else {
                throw MadoError.operationUnavailable("Wayland window role requires a live parent in this event loop")
            }
            parent = window.native
        } else { parent = nil }
        let id = WindowID()
        let native = try backend.makeWindow(attributes, parent: parent) { [weak self] event in
            guard let self, self.accepting else { return }
            if event == .redrawRequested && !redraws.insert(id).inserted { return }
            events.append(.window(id, event))
        }
        let window = LinuxThreadWindow(id: id, native: native, owner: owner)
        windows[id] = window
        return window
    }

    public func createProxy() -> EventLoopProxy { owner.check(); return backend.proxy }
    public func exit() { owner.check(); exiting = true }
    public func availableMonitors() -> [Monitor] { owner.check(); return accepting ? backend.availableMonitors() : [] }
    public func primaryMonitor() -> Monitor? { availableMonitors().first(where: \.isPrimary) }

    public func listenToDevices(_ policy: DeviceEventPolicy) throws {
        try requireActive()
        try backend.listenToDevices(policy) { [weak self] id, event in self?.events.append(.device(id, event)) }
    }

    public func setClipboardText(_ text: String) throws {
        try requireActive()
        guard !text.utf8.contains(0) else { throw MadoError.clipboardContainsNull }
        guard text.utf8.count <= clipboardByteLimit else { throw MadoError.clipboardTextTooLarge }
        try backend.setClipboardText(text)
    }

    public func requestClipboardText(_ completion: @escaping (Result<String?, MadoError>) -> Void) throws {
        try requireActive()
        backend.readClipboardText { [weak self] result in self?.enqueue { completion(result) } }
    }

    public func setLinuxClipboard(_ items: [LinuxTransferItem], selection: LinuxSelection = .clipboard) throws {
        try requireActive()
        try backend.setSelectionItems(linuxTransferItems(items), selection: selection)
    }

    public func requestLinuxClipboardFormats(selection: LinuxSelection = .clipboard,
                                              _ completion: @escaping (Result<[String], MadoError>) -> Void) throws {
        try requireActive()
        backend.requestSelectionFormats(selection) { [weak self] result in self?.enqueue { completion(result) } }
    }

    public func requestLinuxClipboardData(_ mimeType: String, selection: LinuxSelection = .clipboard,
                                           completion: @escaping (Result<Data?, MadoError>) -> Void) throws {
        try requireActive()
        try validateLinuxTransferFormat(mimeType)
        backend.requestSelectionData(mimeType, selection: selection) { [weak self] result in self?.enqueue { completion(result) } }
    }

    public func startLinuxDrag(from window: LinuxThreadWindow, items: [LinuxTransferItem], action: LinuxDragAction = .copy,
                               icon: LinuxDragIcon? = nil,
                               completion: @escaping (LinuxDragAction?) -> Void = { _ in }) throws {
        try startLinuxDrag(from: window, items: items, actions: LinuxDragActions(action),
                           preferred: action, icon: icon, completion: completion)
    }

    public func startLinuxDrag(from window: LinuxThreadWindow, items: [LinuxTransferItem], actions: LinuxDragActions,
                               preferred: LinuxDragAction = .copy, icon: LinuxDragIcon? = nil,
                               completion: @escaping (LinuxDragAction?) -> Void = { _ in }) throws {
        try startLinuxDrag(from: window, payload: LinuxDragPayload(items: linuxTransferItems(items)),
                           actions: actions, preferred: preferred, icon: icon, completion: completion)
    }

    public func startLinuxDrag(from window: LinuxThreadWindow, payload: LinuxDragPayload,
                               actions: LinuxDragActions = .copy, preferred: LinuxDragAction = .copy, icon: LinuxDragIcon? = nil,
                               completion: @escaping (LinuxDragAction?) -> Void = { _ in }) throws {
        try requireActive()
        guard windows[window.id] === window else { throw MadoError.eventLoopInactive }
        try backend.startDrag(window: window.native, payload: payload, actions: actions,
                              preferred: preferred, icon: icon) { [weak self] result in
            self?.enqueue { completion(result) }
        }
    }

    public func cancelLinuxDrag() throws {
        try requireActive()
        backend.cancelDrag()
    }

    /// Resolves a Wayland ask offer after `.linuxDragActionRequested`. Pass nil to reject it.
    public func resolveLinuxDragAction(_ id: UUID, action: LinuxDragAction?) throws {
        try requireActive()
        try backend.resolveDragAction(id, action: action)
    }

    public func requestLinuxDragData(_ id: UUID, mimeType: String,
                                     completion: @escaping (Result<Data?, MadoError>) -> Void) throws {
        try requireActive()
        try validateLinuxTransferFormat(mimeType)
        backend.requestDragData(id, mime: mimeType) { [weak self] result in self?.enqueue { completion(result) } }
    }

    private func enqueue(_ callback: @escaping () -> Void) {
        if accepting && !exiting { callbacks.append(callback) }
    }

    fileprivate func close() {
        accepting = false
        exiting = true
        for window in windows.values { window.destroy() }
        windows.removeAll()
        events.removeAll()
        redraws.removeAll()
        callbacks.removeAll()
    }

    private func requireActive() throws {
        owner.check()
        guard accepting && !exiting else { throw MadoError.eventLoopInactive }
    }
}

private final class LinuxThreadSession {
    let active: LinuxThreadActiveEventLoop
    private let backend: any LinuxTransferBackend
    private let handler: any LinuxThreadApplicationHandler
    private var waitingSince: ContinuousClock.Instant?
    private var priorFlow: ControlFlow = .wait
    private var createdSurfaces = false

    init(backend: any LinuxTransferBackend, handler: any LinuxThreadApplicationHandler, owner: LinuxLoopThread, flow: ControlFlow) {
        self.backend = backend
        self.handler = handler
        active = LinuxThreadActiveEventLoop(backend: backend, owner: owner, flow: flow)
    }

    func delay(limitedBy timeout: Duration?) -> Duration? {
        guard waitingSince != nil, !active.exiting, active.events.isEmpty, active.callbacks.isEmpty else { return .zero }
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
        if cause == .`init` && !active.exiting {
            handler.resumed(active)
            if !active.exiting {
                createdSurfaces = true
                handler.canCreateSurfaces(active)
            }
        }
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
        let callbacks = active.callbacks
        active.callbacks.removeAll()
        for callback in callbacks {
            guard !active.exiting else { break }
            callback()
        }
        guard !active.exiting else { return false }
        handler.aboutToWait(active)
        waitingSince = .now
        priorFlow = active.controlFlow
        return !active.exiting
    }

    func finish() {
        active.exit()
        if createdSurfaces { handler.destroySurfaces(active) }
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
