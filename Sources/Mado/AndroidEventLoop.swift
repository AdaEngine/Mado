#if os(Android)
import CMadoAndroid

private final class AndroidWakeSignal: Sendable {
    let fd: Int32

    init() throws {
        fd = mado_android_eventfd()
        guard fd >= 0 else { throw MadoError.systemCall("eventfd", code: 0) }
    }

    deinit { close(fd) }
}

/// Attaches a Mado application to the Android NativeActivity UI thread.
@MainActor
public enum AndroidActivityHost {
    public static func run(_ application: any ApplicationHandler, activity: UnsafeMutableRawPointer) throws {
        let activity = activity.assumingMemoryBound(to: ANativeActivity.self)
        let host = try AndroidEventLoop(activity: activity)
        try EventLoop(native: host).runApp(application)
    }

    /// Starts Mado on a NativeActivity whose platform callbacks belong to an existing host.
    /// The caller forwards the activity, input-queue and surface changes through the returned session.
    public static func attach(_ application: any ApplicationHandler, activity: UnsafeMutableRawPointer) throws -> AndroidActivitySession {
        let activity = activity.assumingMemoryBound(to: ANativeActivity.self)
        let host = try AndroidEventLoop(activity: activity, managesActivity: false)
        try EventLoop(native: host).runApp(application)
        return AndroidActivitySession(host)
    }
}

/// Binds Mado's event delivery to an existing NativeActivity host on its UI looper.
@MainActor
public final class AndroidActivitySession {
    private let host: AndroidEventLoop

    fileprivate init(_ host: AndroidEventLoop) { self.host = host }

    public func setResumed(_ resumed: Bool) { host.changeActivity(resumed) }
    public func setFocused(_ focused: Bool) { host.setFocus(focused) }
    public func surfaceGeometryChanged() { host.geometryChanged() }
    public func requestRedraw() { host.redrawImmediately() }

    /// Borrows the native window until the next surface change or shutdown.
    public func setSurface(_ address: UnsafeMutableRawPointer?) {
        host.setSurface(address.map { UInt(bitPattern: $0) } ?? 0)
    }

    /// Attaches input to Mado. The activity owner forwards a nil queue before Android destroys it.
    public func setInputQueue(_ address: UnsafeMutableRawPointer?) {
        host.changeInputQueue(address.map { UInt(bitPattern: $0) } ?? 0)
    }

    /// Retires the session before the activity and looper resources are discarded.
    public func finish() { host.destroyActivity() }
}

@MainActor
final class AndroidEventLoop: HostedNativeEventLoop {
    let activity: UnsafeMutablePointer<ANativeActivity>
    private let looper: OpaquePointer
    private let wakeSignal: AndroidWakeSignal
    private let timer: Int32
    private let managesActivity: Bool
    private var session: EventLoopSession?
    private var inputQueue: OpaquePointer?
    private var isDestroying = false
    private(set) var surface: OpaquePointer?
    private(set) var foreground = false
    private(set) var window: AndroidWindow?
    private(set) var hasIMEBridge = false
    private var hasFileDropBridge = false

    init(activity: UnsafeMutablePointer<ANativeActivity>, managesActivity: Bool = true) throws {
        guard let looper = ALooper_forThread() else { throw MadoError.operationUnavailable("Android UI looper") }
        self.activity = activity
        self.looper = looper
        self.managesActivity = managesActivity
        wakeSignal = try AndroidWakeSignal()
        timer = mado_android_timer()
        guard timer >= 0 else { throw MadoError.systemCall("timerfd_create", code: 0) }
    }

    deinit { close(timer) }

    var defersSurfaceCreation: Bool { true }

    var proxy: EventLoopProxy {
        let signal = wakeSignal
        return EventLoopProxy { mado_android_wake(signal.fd) }
    }

    func begin() throws {
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback = Int32(ALOOPER_POLL_CALLBACK)
        let readable = Int32(ALOOPER_EVENT_INPUT)
        guard ALooper_addFd(looper, timer, callback, readable, androidLooperCallback, context) == 1 else {
            throw MadoError.operationUnavailable("Android timer registration")
        }
        guard ALooper_addFd(looper, wakeSignal.fd, callback, readable, androidLooperCallback, context) == 1 else {
            ALooper_removeFd(looper, timer)
            throw MadoError.operationUnavailable("Android wake registration")
        }
        guard managesActivity else { return }
        activity.pointee.instance = Unmanaged.passRetained(self).toOpaque()
        let host = Int64(truncatingIfNeeded: UInt(bitPattern: context))
        hasIMEBridge = mado_android_ime_bind(activity, host, madoAndroidIMEEvent) == 0
        hasFileDropBridge = hasIMEBridge && mado_android_file_drop_bind(activity, madoAndroidFilesDropped) == 0
        let callbacks = activity.pointee.callbacks!
        callbacks.pointee.onDestroy = { activity in withAndroidHost(activity) { $0.destroyActivity() } }
        callbacks.pointee.onResume = { activity in withAndroidHost(activity) { $0.changeActivity(true) } }
        callbacks.pointee.onPause = { activity in withAndroidHost(activity) { $0.changeActivity(false) } }
        callbacks.pointee.onConfigurationChanged = { activity in withAndroidHost(activity) { $0.geometryChanged() } }
        callbacks.pointee.onWindowFocusChanged = { activity, focused in
            withAndroidHost(activity) { $0.setFocus(focused != 0) }
        }
        callbacks.pointee.onNativeWindowCreated = { activity, window in
            let address = window.map { UInt(bitPattern: $0) } ?? 0
            withAndroidHost(activity) { $0.setSurface(address) }
        }
        callbacks.pointee.onNativeWindowResized = { activity, _ in withAndroidHost(activity) { $0.geometryChanged() } }
        callbacks.pointee.onNativeWindowRedrawNeeded = { activity, _ in
            withAndroidHost(activity) { $0.redrawImmediately() }
        }
        callbacks.pointee.onNativeWindowDestroyed = { activity, _ in
            withAndroidHost(activity) { $0.setSurface(0) }
        }
        callbacks.pointee.onInputQueueCreated = { activity, queue in
            let address = queue.map { UInt(bitPattern: $0) } ?? 0
            withAndroidHost(activity) { $0.changeInputQueue(address) }
        }
        callbacks.pointee.onInputQueueDestroyed = { activity, _ in
            withAndroidHost(activity) { $0.changeInputQueue(0) }
        }
    }

    func end() {
        if hasIMEBridge {
            _ = mado_android_ime_bind(activity, 0, nil)
            hasIMEBridge = false
            hasFileDropBridge = false
        }
        changeInputQueue(0)
        ALooper_removeFd(looper, timer)
        ALooper_removeFd(looper, wakeSignal.fd)
        session = nil
        if managesActivity && !isDestroying { ANativeActivity_finish(activity) }
    }

    func attach(_ session: EventLoopSession) { self.session = session }

    func scheduleStep(after delay: Duration?) {
        guard let delay else { mado_android_schedule(timer, 0, 0); return }
        // A nonzero interval keeps poll mode from starving the Android UI thread.
        let parts = max(.milliseconds(1), delay).components
        mado_android_schedule(timer, parts.seconds, Int(parts.attoseconds / 1_000_000_000))
    }

    func wait(timeout: Duration?) throws {}
    func pumpEvents() -> Bool { !isDestroying }
    func takeWakeUp() -> Bool { mado_android_take(wakeSignal.fd) != 0 }

    func handleLooper(_ fd: Int32) -> Int32 {
        if fd == timer { _ = mado_android_take(timer) }
        if fd != timer && fd != wakeSignal.fd { readInput() }
        session?.stepFromHost(self)
        return session == nil ? 0 : 1
    }

    func createWindow(_ attributes: WindowAttributes, events: @escaping (WindowEvent) -> Void) throws -> any NativeWindow {
        guard surface != nil else { throw MadoError.operationUnavailable("Android window surface") }
        guard window == nil else { throw MadoError.operationUnavailable("A second Android window") }
        let window = AndroidWindow(owner: self, events: events)
        self.window = window
        if hasFileDropBridge { mado_android_file_drop_enable(activity, 1) }
        window.setTitle(attributes.title)
        if attributes.isFullscreen { window.setFullscreen(true) }
        window.publishGeometry()
        return window
    }

    func dropWindow() {
        if hasFileDropBridge { mado_android_file_drop_enable(activity, 0) }
        window = nil
    }

    var scale: Double {
        let density = mado_android_density(activity)
        return density > 0 && density < 10_000 ? Double(density) / 160 : 1
    }

    var size: PhysicalSize {
        guard let surface else { return PhysicalSize(width: 0, height: 0) }
        return PhysicalSize(width: UInt32(clamping: ANativeWindow_getWidth(surface)),
                            height: UInt32(clamping: ANativeWindow_getHeight(surface)))
    }

    func availableMonitors() -> [Monitor] {
        guard surface != nil else { return [] }
        return [Monitor(name: "Android activity display", position: PhysicalPosition(x: 0, y: 0), size: size,
                        scaleFactor: scale, refreshRateMillihertz: nil, isPrimary: true)]
    }

    func setClipboardText(_ text: String) throws {
        let accepted = Array(text.utf16).withUnsafeBufferPointer {
            mado_android_clipboard_write(activity, $0.baseAddress, Int32($0.count))
        }
        if accepted != 1 { throw MadoError.operationUnavailable("Android clipboard write") }
    }

    func requestClipboardText(_ reply: @escaping ClipboardReply) {
        var units: UnsafeMutablePointer<UInt16>?
        var count: Int32 = 0
        let result = mado_android_clipboard_read(activity, Int32(clipboardByteLimit), &units, &count)
        defer { if let units { free(units) } }
        switch result {
        case 1:
            let text = String(decoding: UnsafeBufferPointer(start: units, count: Int(count)), as: UTF16.self)
            reply(text.utf8.count <= clipboardByteLimit ? .success(text) : .failure(.clipboardTextTooLarge))
        case 0: reply(.success(nil))
        case -2: reply(.failure(.clipboardTextTooLarge))
        default: reply(.failure(.operationUnavailable("Android clipboard read")))
        }
    }

    func changeActivity(_ resumed: Bool) {
        foreground = resumed
        session?.activityChanged(resumed)
        scheduleStep(after: .zero)
    }

    func setSurface(_ address: UInt) {
        guard session != nil else { return }
        let next = OpaquePointer(bitPattern: address)
        if let surface, surface != next { session?.surfaceAvailabilityChanged(false) }
        if address == 0 {
            surface = nil
        } else {
            surface = next
            session?.surfaceAvailabilityChanged(true)
            geometryChanged()
        }
        scheduleStep(after: .zero)
    }

    func geometryChanged() { window?.publishGeometry() }
    func setFocus(_ focused: Bool) { window?.setFocus(focused) }

    func redrawImmediately() {
        window?.requestRedraw()
        session?.stepFromHost(self)
    }

    func destroyActivity() {
        guard !isDestroying else { return }
        isDestroying = true
        if surface != nil { setSurface(0) }
        session?.finish()
        if managesActivity {
            let context = activity.pointee.instance
            activity.pointee.instance = nil
            if let context { Unmanaged<AndroidEventLoop>.fromOpaque(context).release() }
        }
    }

    func changeInputQueue(_ address: UInt) {
        if let inputQueue { AInputQueue_detachLooper(inputQueue) }
        inputQueue = OpaquePointer(bitPattern: address)
        if let inputQueue, session != nil {
            AInputQueue_attachLooper(inputQueue, looper, Int32(ALOOPER_POLL_CALLBACK), androidLooperCallback,
                                     Unmanaged.passUnretained(self).toOpaque())
        }
    }

    private func readInput() {
        guard let inputQueue else { return }
        var input: OpaquePointer?
        for _ in 0..<256 {
            guard AInputQueue_getEvent(inputQueue, &input) >= 0, let input else { break }
            if AInputQueue_preDispatchEvent(inputQueue, input) != 0 { continue }
            let handled = window?.handleInput(input) ?? false
            AInputQueue_finishEvent(inputQueue, input, handled ? 1 : 0)
        }
    }
}

private let androidLooperCallback: ALooper_callbackFunc = { fd, _, context in
    guard let context else { return 0 }
    let host = Unmanaged<AndroidEventLoop>.fromOpaque(context).takeUnretainedValue()
    return MainActor.assumeIsolated { host.handleLooper(fd) }
}

private func withAndroidHost(_ activity: UnsafeMutablePointer<ANativeActivity>?,
                             _ action: @MainActor (AndroidEventLoop) -> Void) {
    guard let context = activity?.pointee.instance else { return }
    let host = Unmanaged<AndroidEventLoop>.fromOpaque(context).takeUnretainedValue()
    MainActor.assumeIsolated { action(host) }
}

private func madoAndroidIMEEvent(_ env: UnsafeMutableRawPointer?, _ type: UnsafeMutableRawPointer?,
                               _ peer: Int64, _ kind: Int32, _ value: UnsafeMutableRawPointer?,
                               _ first: Int32, _ last: Int32) {
    guard let env, let value, let text = androidString(env, value),
          let context = UnsafeMutableRawPointer(bitPattern: UInt(truncatingIfNeeded: peer)) else { return }
    let host = Unmanaged<AndroidEventLoop>.fromOpaque(context).takeUnretainedValue()
    MainActor.assumeIsolated { host.window?.handleIME(kind, text: text, first: Int(first), last: Int(last)) }
}

private func madoAndroidFilesDropped(_ env: UnsafeMutableRawPointer?, _ type: UnsafeMutableRawPointer?,
                                     _ peer: Int64, _ paths: UnsafeMutableRawPointer?) -> UInt8 {
    guard let env, let paths, let context = UnsafeMutableRawPointer(bitPattern: UInt(truncatingIfNeeded: peer)) else { return 0 }
    var files: [String] = []
    for index in 0..<mado_android_drop_count(env, paths) {
        guard let path = mado_android_drop_path(env, paths, index) else { return 0 }
        let value = androidString(env, path)
        mado_android_release_local(env, path)
        guard let value else { return 0 }
        files.append(value)
    }
    guard !files.isEmpty else { return 0 }
    let host = Unmanaged<AndroidEventLoop>.fromOpaque(context).takeUnretainedValue()
    let droppedFiles = files
    return MainActor.assumeIsolated {
        guard let window = host.window else { return 0 }
        window.receiveFiles(droppedFiles)
        return 1
    }
}

private func androidString(_ env: UnsafeMutableRawPointer, _ value: UnsafeMutableRawPointer) -> String? {
    var count: Int32 = 0
    guard let units = mado_android_get_string(env, value, &count) else { return nil }
    defer { mado_android_release_string(env, value, units) }
    return String(decoding: UnsafeBufferPointer(start: units, count: Int(count)), as: UTF16.self)
}
#endif
