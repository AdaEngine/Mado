import Foundation

public enum MadoError: Error, LocalizedError {
    case requiresMainThread
    case eventLoopAlreadyRunning
    case eventLoopAlreadyUsed
    case eventLoopInactive
    case displayUnavailable
    case unsupportedPlatform
    case operationUnavailable(String)
    case clipboardContainsNull
    case clipboardTextTooLarge
    case clipboardRequestTimedOut
    case invalidIMESurroundingText
    case systemCall(String, code: UInt32)

    public var errorDescription: String? {
        switch self {
        case .requiresMainThread: "Mado requires the main thread."
        case .eventLoopAlreadyRunning: "A Mado event loop is already running."
        case .eventLoopAlreadyUsed: "This event loop has already run."
        case .eventLoopInactive: "The event loop is no longer accepting new windows."
        case .displayUnavailable: "Mado could not connect to the X11 display."
        case .unsupportedPlatform: "Mado has no window backend for this platform."
        case .operationUnavailable(let operation): "\(operation) is unavailable on this platform."
        case .clipboardContainsNull: "Clipboard text cannot contain a null character."
        case .clipboardTextTooLarge: "Clipboard text exceeds the supported size."
        case .clipboardRequestTimedOut: "The clipboard owner did not respond in time."
        case .invalidIMESurroundingText: "The surrounding text must be NUL-free and the selection must use valid UTF-8 offsets."
        case .systemCall(let name, let code): "\(name) failed with system error \(code)."
        }
    }
}

typealias ClipboardReply = @MainActor (Result<String?, MadoError>) -> Void

#if os(Linux)
public enum LinuxBackend: Sendable {
    case automatic, x11, wayland
}
#endif

let clipboardByteLimit = 64 * 1024 * 1024

/// Wakes an event loop from another thread.
public struct EventLoopProxy: Sendable {
    private let signal: @Sendable () -> Void

    init(signal: @escaping @Sendable () -> Void) { self.signal = signal }

    /// Wakes the event loop from any thread. Pending wake requests may be merged.
    public func wakeUp() { signal() }
}

@MainActor
protocol NativeEventLoop: AnyObject {
    var proxy: EventLoopProxy { get }
    func begin() throws
    func end()
    func wait(timeout: Duration?) throws
    func pumpEvents() -> Bool
    func takeWakeUp() -> Bool
    func availableMonitors() -> [Monitor]
    func setClipboardText(_ text: String) throws
    func requestClipboardText(_ reply: @escaping ClipboardReply)
    func listenToDevices(_ policy: DeviceEventPolicy, _ emit: @escaping (DeviceID, DeviceEvent) -> Void) throws
    func createWindow(
        _ attributes: WindowAttributes,
        events: @escaping (WindowEvent) -> Void
    ) throws -> any NativeWindow
}

extension NativeEventLoop {
    func listenToDevices(_ policy: DeviceEventPolicy, _ emit: @escaping (DeviceID, DeviceEvent) -> Void) throws {
        guard policy == .never else { throw MadoError.operationUnavailable("Raw device events") }
    }
}

@MainActor
protocol HostedNativeEventLoop: NativeEventLoop {
    var defersSurfaceCreation: Bool { get }
    func attach(_ session: EventLoopSession)
    func scheduleStep(after delay: Duration?)
}

extension HostedNativeEventLoop { var defersSurfaceCreation: Bool { false } }

/// The application-facing controls for an active event-loop session.
@MainActor
public final class ActiveEventLoop {
    private enum PendingEvent {
        case window(WindowID, WindowEvent)
        case device(DeviceID, DeviceEvent)
    }

    private let native: any NativeEventLoop
    private var windows: [WindowID: Window] = [:]
    private var events: [PendingEvent] = []
    private var pendingRedraws: Set<WindowID> = []
    private var clipboardCallbacks: [@MainActor () -> Void] = []
    private var isActive = true

    public var controlFlow: ControlFlow = .wait
    public private(set) var isExiting = false

    fileprivate init(native: any NativeEventLoop, controlFlow: ControlFlow) {
        self.native = native
        self.controlFlow = controlFlow
    }

    /// Creates a window or claims the surface made available by the application host.
    public func createWindow(_ attributes: WindowAttributes = WindowAttributes()) throws -> Window {
        guard isActive && !isExiting else { throw MadoError.eventLoopInactive }
        let id = WindowID()
        let receive: (WindowEvent) -> Void = { [weak self] event in
            self?.enqueue(event, for: id)
        }
        let nativeWindow: any NativeWindow
        #if os(Linux)
        if let role = attributes.linux.waylandRole {
            guard let backend = native as? WaylandEventLoop, let parent = windows[role.parent]?.native as? WaylandWindow else {
                throw MadoError.operationUnavailable("Wayland window role requires a live parent in this event loop")
            }
            nativeWindow = try backend.makeWindow(attributes, parent: parent, events: receive)
        } else {
            nativeWindow = try native.createWindow(attributes, events: receive)
        }
        #elseif os(macOS)
        if let role = attributes.appKit.role {
            guard let backend = native as? AppKitEventLoop,
                  let parent = windows[role.parent]?.native as? AppKitWindow, parent.alive else {
                throw MadoError.operationUnavailable("An AppKit child requires a live parent in this event loop")
            }
            nativeWindow = try backend.makeChildWindow(attributes, role: role, parent: parent, events: receive)
        } else {
            nativeWindow = try native.createWindow(attributes, events: receive)
        }
        #else
        nativeWindow = try native.createWindow(attributes, events: receive)
        #endif
        let window = Window(id: id, native: nativeWindow)
        windows[id] = window
        return window
    }

    public func createProxy() -> EventLoopProxy { native.proxy }
    /// Requests the end of the current session.
    public func exit() { isExiting = true }

    public func listenToDevices(_ policy: DeviceEventPolicy) throws {
        guard isActive && !isExiting else { throw MadoError.eventLoopInactive }
        try native.listenToDevices(policy) { [weak self] id, event in
            self?.events.append(.device(id, event))
        }
    }

    #if os(Windows)
    private func windowsBackend() throws(MadoError) -> Win32EventLoop {
        guard isActive && !isExiting else { throw .eventLoopInactive }
        guard let windows = native as? Win32EventLoop else { throw .unsupportedPlatform }
        return windows
    }

    public func setWindowsClipboard(_ items: [WindowsTransferItem]) throws {
        try windowsBackend().setClipboardItems(items)
    }

    public func windowsClipboardFormats() throws -> [WindowsTransferFormat] { try windowsBackend().clipboardFormats() }
    public func readWindowsClipboard(_ format: WindowsTransferFormat) throws -> Data? {
        try windowsBackend().clipboardItem(format)
    }

    /// Runs the OLE drag loop until the user drops the data or cancels the gesture.
    public func startWindowsDrag(_ items: [WindowsTransferItem], actions: WindowsDragActions = .copy) throws -> WindowsDragResult {
        try windowsBackend().startDrag(items, actions: actions)
    }
    #endif

    #if os(Linux)
    private func linuxTransferBackend() throws(MadoError) -> any LinuxTransferBackend {
        guard isActive && !isExiting else { throw .eventLoopInactive }
        guard let backend = native as? any LinuxTransferBackend else { throw .unsupportedPlatform }
        return backend
    }

    public func setLinuxClipboard(_ items: [LinuxTransferItem], selection: LinuxSelection = .clipboard) throws {
        try linuxTransferBackend().setSelectionItems(linuxTransferItems(items), selection: selection)
    }

    public func requestLinuxClipboardFormats(
        selection: LinuxSelection = .clipboard,
        _ completion: @escaping @MainActor (Result<[String], MadoError>) -> Void
    ) throws {
        try linuxTransferBackend().requestSelectionFormats(selection) { [weak self] result in
            self?.clipboardCallbacks.append { completion(result) }
        }
    }

    public func requestLinuxClipboardData(
        _ mimeType: String,
        selection: LinuxSelection = .clipboard,
        completion: @escaping @MainActor (Result<Data?, MadoError>) -> Void
    ) throws {
        try validateLinuxTransferFormat(mimeType)
        try linuxTransferBackend().requestSelectionData(mimeType, selection: selection) { [weak self] result in
            self?.clipboardCallbacks.append { completion(result) }
        }
    }

    /// Begin a drag from a pointer press or touch-down on this window.
    public func startLinuxDrag(
        from window: Window,
        items: [LinuxTransferItem],
        action: LinuxDragAction = .copy,
        icon: LinuxDragIcon? = nil,
        completion: @escaping @MainActor (LinuxDragAction?) -> Void = { _ in }
    ) throws {
        try startLinuxDrag(from: window, items: items, actions: LinuxDragActions(action),
                           preferred: action, icon: icon, completion: completion)
    }

    public func startLinuxDrag(
        from window: Window,
        items: [LinuxTransferItem],
        actions: LinuxDragActions,
        preferred: LinuxDragAction = .copy,
        icon: LinuxDragIcon? = nil,
        completion: @escaping @MainActor (LinuxDragAction?) -> Void = { _ in }
    ) throws {
        try startLinuxDrag(from: window, payload: LinuxDragPayload(items: linuxTransferItems(items)),
                           actions: actions, preferred: preferred, icon: icon, completion: completion)
    }

    public func startLinuxDrag(
        from window: Window,
        payload: LinuxDragPayload,
        actions: LinuxDragActions = .copy,
        preferred: LinuxDragAction = .copy,
        icon: LinuxDragIcon? = nil,
        completion: @escaping @MainActor (LinuxDragAction?) -> Void = { _ in }
    ) throws {
        guard windows[window.id] === window, let nativeWindow = window.native as? any LinuxWindowControls else {
            throw MadoError.eventLoopInactive
        }
        try linuxTransferBackend().startDrag(window: nativeWindow, payload: payload,
                                             actions: actions, preferred: preferred, icon: icon) { [weak self] result in
            self?.clipboardCallbacks.append { completion(result) }
        }
    }

    public func cancelLinuxDrag() throws { try linuxTransferBackend().cancelDrag() }

    /// Resolves a Wayland ask offer after `.linuxDragActionRequested`. Pass nil to reject it.
    public func resolveLinuxDragAction(_ id: UUID, action: LinuxDragAction?) throws {
        try linuxTransferBackend().resolveDragAction(id, action: action)
    }

    /// Requests one advertised format while the drag offer is active.
    public func requestLinuxDragData(_ id: UUID, mimeType: String,
                                     completion: @escaping @MainActor (Result<Data?, MadoError>) -> Void) throws {
        try validateLinuxTransferFormat(mimeType)
        try linuxTransferBackend().requestDragData(id, mime: mimeType) { [weak self] result in
            self?.clipboardCallbacks.append { completion(result) }
        }
    }
    #endif

    #if os(macOS)
    /// Writes multiple pasteboard items with one or more representations per item.
    public func setAppKitClipboardItems(_ items: [AppKitDragItem]) throws {
        try activeAppKitBackend().setClipboardItems(items)
    }

    public func appKitClipboardFormats() throws -> [String] {
        try activeAppKitBackend().clipboardFormats()
    }

    /// Reads only the requested pasteboard formats. The system may prompt for access.
    public func readAppKitClipboardItems(formats: [String]) throws -> [AppKitDragItem] {
        try activeAppKitBackend().readClipboardItems(formats: formats)
    }

    public func setAppKitAllowsAutomaticWindowTabbing(_ enabled: Bool) throws {
        try activeAppKitBackend().setAutomaticWindowTabbing(enabled)
    }

    public func appKitAllowsAutomaticWindowTabbing() throws -> Bool {
        try activeAppKitBackend().allowsAutomaticWindowTabbing
    }

    public func hideAppKitApplication() throws { try activeAppKitBackend().hideApplication() }
    public func hideOtherAppKitApplications() throws { try activeAppKitBackend().hideOtherApplications() }

    private func activeAppKitBackend() throws -> AppKitEventLoop {
        guard isActive && !isExiting else { throw MadoError.eventLoopInactive }
        guard let backend = native as? AppKitEventLoop else { throw MadoError.unsupportedPlatform }
        return backend
    }
    #endif

    public func availableMonitors() -> [Monitor] {
        isActive ? native.availableMonitors() : []
    }

    /// Returns nil when the display server has not designated a primary monitor.
    public func primaryMonitor() -> Monitor? { availableMonitors().first(where: \.isPrimary) }

    /// Publishes Unicode text to the system clipboard. An empty string is valid.
    public func setClipboardText(_ text: String) throws {
        guard isActive && !isExiting else { throw MadoError.eventLoopInactive }
        guard !text.utf8.contains(0) else { throw MadoError.clipboardContainsNull }
        guard text.utf8.count <= clipboardByteLimit else { throw MadoError.clipboardTextTooLarge }
        try native.setClipboardText(text)
    }

    /// Reads clipboard text without blocking the application while waiting for an X11 owner.
    /// The callback runs on the main thread. A successful nil result means no text is available.
    /// Pending callbacks are cancelled when the event loop exits.
    public func requestClipboardText(
        _ completion: @escaping @MainActor (Result<String?, MadoError>) -> Void
    ) throws {
        guard isActive && !isExiting else { throw MadoError.eventLoopInactive }
        native.requestClipboardText { [weak self] result in
            self?.clipboardCallbacks.append { completion(result) }
        }
    }

    private func enqueue(_ event: WindowEvent, for id: WindowID) {
        guard isActive else { return }
        if event == .redrawRequested && !pendingRedraws.insert(id).inserted { return }
        events.append(.window(id, event))
    }

    fileprivate var hasPendingEvents: Bool { !events.isEmpty || !clipboardCallbacks.isEmpty }

    fileprivate func dispatchEvents(to application: any ApplicationHandler) {
        let batch = events
        events.removeAll()
        for event in batch {
            guard !isExiting else { break }
            switch event {
            case .window(let id, let event):
                #if os(macOS)
                if case .scaleFactorChanged(let scale) = event, let owner = windows[id]?.native as? AppKitWindow {
                    guard let proposed = owner.scaleProposal(for: scale) else { continue }
                    let requested = application.appKitSurfaceSizeForScaleChange(self, windowID: id,
                        scaleFactor: scale, suggestedSize: proposed)
                    guard !isExiting, owner.alive else { continue }
                    let finalSize = owner.finishScaleChange(scale, requested: requested)
                    guard owner.alive else { continue }
                    application.windowEvent(self, windowID: id, event: event)
                    if let finalSize, !isExiting, owner.alive {
                        application.windowEvent(self, windowID: id, event: .surfaceResized(finalSize))
                    }
                    continue
                }
                #endif
                if event == .redrawRequested { pendingRedraws.remove(id) }
                if event == .destroyed { windows.removeValue(forKey: id) }
                application.windowEvent(self, windowID: id, event: event)
            case .device(let id, let event):
                application.deviceEvent(self, deviceID: id, event: event)
            }
        }
        let callbacks = clipboardCallbacks
        clipboardCallbacks.removeAll()
        for callback in callbacks {
            guard !isExiting else { break }
            callback()
        }
    }

    fileprivate func shutDown() {
        isActive = false
        for window in windows.values { window.destroy() }
        windows.removeAll()
        events.removeAll()
        pendingRedraws.removeAll()
        clipboardCallbacks.removeAll()
    }
}

/// The main-actor loop that dispatches native events to an application handler.
@MainActor
public final class EventLoop {
    private static var isRunning = false
    private let native: any NativeEventLoop
    private var hasRun = false
    #if os(Windows) || os(Linux) || os(macOS)
    private var pumpSession: EventLoopSession?
    private var isPumping = false
    #endif

    public var controlFlow: ControlFlow = .wait

    public init() throws {
        #if !os(WASI)
        guard Thread.isMainThread else { throw MadoError.requiresMainThread }
        #endif
        #if os(Windows)
        native = try Win32EventLoop()
        #elseif os(Linux)
        native = try makeLinuxBackend(.automatic)
        #elseif os(macOS)
        native = AppKitEventLoop()
        #elseif os(iOS) || os(visionOS)
        native = UIKitEventLoop()
        #elseif os(WASI)
        native = WebEventLoop()
        #else
        throw MadoError.unsupportedPlatform
        #endif
    }

    #if os(Linux)
    public init(linuxBackend: LinuxBackend) throws {
        guard Thread.isMainThread else { throw MadoError.requiresMainThread }
        native = try makeLinuxBackend(linuxBackend)
    }
    #endif

    #if os(macOS)
    public init(appKit options: AppKitEventLoopOptions) throws {
        guard Thread.isMainThread else { throw MadoError.requiresMainThread }
        native = AppKitEventLoop(options: options)
    }
    #endif

    #if os(Windows)
    public init(windows options: WindowsEventLoopOptions) throws {
        guard Thread.isMainThread else { throw MadoError.requiresMainThread }
        native = try Win32EventLoop(options: options)
    }
    #endif

    #if os(Windows) || os(Linux) || os(macOS)
    deinit {
        guard let session = pumpSession else { return }
        if Thread.isMainThread { MainActor.assumeIsolated { session.finish() } }
        else { Task { @MainActor in session.finish() } }
    }

    /// Runs a fresh session until the application exits. The event loop can be reused after it returns.
    public func runAppOnDemand(_ application: any ApplicationHandler) throws {
        try runSession(application, reusable: true)
    }

    /// Starts a desktop session whose events are driven by subsequent calls to `pumpEvents`.
    public func startPumping(_ application: any ApplicationHandler) throws {
        pumpSession = try beginSession(application, reusable: true)
    }

    /// Dispatches a batch and returns false once the application exits. A nil timeout allows waiting indefinitely.
    @discardableResult
    public func pumpEvents(timeout: Duration? = .zero) throws -> Bool {
        guard !isPumping else { throw MadoError.eventLoopAlreadyRunning }
        guard let session = pumpSession else { throw MadoError.eventLoopInactive }
        isPumping = true
        defer { isPumping = false }
        do {
            let delay = session.pumpDelay(limitedBy: timeout)
            if delay != .zero { try native.wait(timeout: delay) }
            if case .exit = session.step() {
                pumpSession = nil
                session.finish()
                return false
            }
            return true
        } catch {
            pumpSession = nil
            session.finish()
            throw error
        }
    }

    /// Closes the pumped session and its windows.
    public func stopPumping() {
        guard let session = pumpSession else { return }
        if isPumping { session.requestExit(); return }
        pumpSession = nil
        session.finish()
    }
    #endif

    init(native: any NativeEventLoop) { self.native = native }

    public func createProxy() -> EventLoopProxy { native.proxy }

    public func runApp(_ application: any ApplicationHandler) throws {
        try runSession(application, reusable: false)
    }

    private func beginSession(_ application: any ApplicationHandler, reusable: Bool) throws -> EventLoopSession {
        #if !os(WASI)
        guard Thread.isMainThread else { throw MadoError.requiresMainThread }
        #endif
        guard !hasRun || reusable else { throw MadoError.eventLoopAlreadyUsed }
        guard !Self.isRunning else { throw MadoError.eventLoopAlreadyRunning }
        try native.begin()
        hasRun = true
        Self.isRunning = true

        return EventLoopSession(native: native, application: application, controlFlow: controlFlow) {
            Self.isRunning = false
        }
    }

    private func runSession(_ application: any ApplicationHandler, reusable: Bool) throws {
        let session = try beginSession(application, reusable: reusable)
        if let host = native as? any HostedNativeEventLoop {
            host.attach(session)
            session.stepFromHost(host)
            #if os(iOS) || os(visionOS)
            if let uiKit = host as? UIKitEventLoop {
                defer { session.finish() }
                try uiKit.runApplication()
            }
            #endif
            return
        }
        defer { session.finish() }
        while case .wait(let delay) = session.step() {
            if delay != .zero { try native.wait(timeout: delay) }
        }
    }
}

@MainActor
final class EventLoopSession {
    enum NextStep {
        case exit
        case wait(Duration?)
    }
    private let native: any NativeEventLoop
    private let application: any ApplicationHandler
    private let active: ActiveEventLoop
    private let onFinish: () -> Void
    private var waitingSince: ContinuousClock.Instant?
    private var previousFlow: ControlFlow = .wait
    private var finished = false
    private var hostedSurfacesAvailable = false

    init(native: any NativeEventLoop, application: any ApplicationHandler, controlFlow: ControlFlow,
         onFinish: @escaping () -> Void) {
        self.native = native
        self.application = application
        active = ActiveEventLoop(native: native, controlFlow: controlFlow)
        self.onFinish = onFinish
    }

    func stepFromHost(_ host: any HostedNativeEventLoop) {
        guard !finished else { return }
        switch step() {
        case .wait(let delay): host.scheduleStep(after: delay)
        case .exit: finish()
        }
    }

    #if os(Windows) || os(Linux) || os(macOS)
    func requestExit() { active.exit() }

    func pumpDelay(limitedBy timeout: Duration?) -> Duration? {
        guard waitingSince != nil, !active.isExiting, !active.hasPendingEvents else { return .zero }
        switch active.controlFlow {
        case .poll: return .zero
        case .wait: return timeout
        case .waitUntil(let deadline):
            let delay = max(.zero, ContinuousClock.now.duration(to: deadline))
            return timeout.map { min(delay, $0) } ?? delay
        }
    }
    #endif

    func step() -> NextStep {
        let cause = nextCause()
        application.newEvents(active, cause: cause)
        let hostDefersSurfaces = (native as? any HostedNativeEventLoop)?.defersSurfaceCreation == true
        if cause == .`init` && !active.isExiting && !hostDefersSurfaces { application.canCreateSurfaces(active) }
        if !active.isExiting && !native.pumpEvents() { active.exit() }
        if !active.isExiting && native.takeWakeUp() { application.proxyWakeUp(active) }
        active.dispatchEvents(to: application)
        guard !active.isExiting else { return .exit }
        application.aboutToWait(active)
        guard !active.isExiting else { return .exit }

        let start = ContinuousClock.now
        waitingSince = start
        previousFlow = active.controlFlow
        if active.hasPendingEvents { return .wait(.zero) }
        switch previousFlow {
        case .poll: return .wait(.zero)
        case .wait: return .wait(nil)
        case .waitUntil(let deadline): return .wait(max(.zero, start.duration(to: deadline)))
        }
    }

    func surfaceAvailabilityChanged(_ available: Bool) {
        guard !finished && available != hostedSurfacesAvailable else { return }
        if available && active.isExiting { return }
        hostedSurfacesAvailable = available
        if available { application.canCreateSurfaces(active) } else { application.destroySurfaces(active) }
    }

    func activityChanged(_ resumed: Bool) {
        guard !finished && !active.isExiting else { return }
        if resumed { application.resumed(active) } else { application.suspended(active) }
    }

    private func nextCause() -> StartCause {
        guard let start = waitingSince else { return .`init` }
        switch previousFlow {
        case .poll: return .poll
        case .wait: return .waitCancelled(start: start, requestedResume: nil)
        case .waitUntil(let deadline) where ContinuousClock.now >= deadline:
            return .resumeTimeReached(start: start, requestedResume: deadline)
        case .waitUntil(let deadline): return .waitCancelled(start: start, requestedResume: deadline)
        }
    }

    func finish() {
        guard !finished else { return }
        surfaceAvailabilityChanged(false)
        finished = true
        active.exit()
        active.shutDown()
        application.exiting(active)
        native.end()
        onFinish()
    }
}
