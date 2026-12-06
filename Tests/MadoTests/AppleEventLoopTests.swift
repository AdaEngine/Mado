#if os(macOS)
import Testing
@testable import Mado

@MainActor
private final class RecordingApplication: ApplicationHandler {
    var causes: [StartCause] = []
    var surfaceCount = 0
    var exited = false
    var wakeCount = 0
    func newEvents(_ loop: ActiveEventLoop, cause: StartCause) { causes.append(cause) }
    func canCreateSurfaces(_ loop: ActiveEventLoop) { surfaceCount += 1 }
    func windowEvent(_ loop: ActiveEventLoop, windowID: WindowID, event: WindowEvent) {}
    func proxyWakeUp(_ loop: ActiveEventLoop) { wakeCount += 1 }
    func exiting(_ loop: ActiveEventLoop) { exited = true }
}

@Suite(.serialized) @MainActor
struct AppKitTests {}

extension AppKitTests {
@Suite(.serialized) @MainActor
struct AppleEventLoopTests {
    @Test func desktopPumpWakesAndSupportsFreshSessions() throws {
        let loop = try EventLoop()
        for _ in 0..<2 {
            let application = RecordingApplication()
            try loop.startPumping(application)
            defer { loop.stopPumping() }
            #expect(try loop.pumpEvents())
            #expect(application.causes.first == .`init`)
            #expect(application.surfaceCount == 1)
            let proxy = loop.createProxy()
            proxy.wakeUp()
            proxy.wakeUp()
            #expect(try loop.pumpEvents(timeout: .milliseconds(50)))
            #expect(application.wakeCount == 1)
            loop.stopPumping()
            #expect(application.exited)
        }
    }
}
}
#endif
