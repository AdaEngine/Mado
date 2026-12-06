#if os(macOS)
import Testing
@testable import Mado

@MainActor
private final class ScaleApplication: ApplicationHandler {
    var window: Window?
    var startupError: (any Error)?
    var scales: [Double] = []
    var sizes: [PhysicalSize] = []
    var proposals: [PhysicalSize] = []
    let target = PhysicalSize(width: 720, height: 480)

    func canCreateSurfaces(_ eventLoop: ActiveEventLoop) {
        do { window = try eventLoop.createWindow(.init(isVisible: false)) }
        catch { startupError = error }
    }

    func appKitSurfaceSizeForScaleChange(_ eventLoop: ActiveEventLoop, windowID: WindowID,
                                         scaleFactor: Double, suggestedSize: PhysicalSize) -> PhysicalSize? {
        proposals.append(suggestedSize)
        return target
    }

    func windowEvent(_ eventLoop: ActiveEventLoop, windowID: WindowID, event: WindowEvent) {
        switch event {
        case .scaleFactorChanged(let scale): scales.append(scale)
        case .surfaceResized(let size): sizes.append(size)
        default: break
        }
    }
}

extension AppKitTests {
@Suite @MainActor
struct AppKitScaleTests {
    @Test func initialScaleNegotiationPublishesOnlyTheFinalSize() throws {
        let loop = try EventLoop()
        let app = ScaleApplication()
        try loop.startPumping(app)
        defer { loop.stopPumping() }
        try loop.pumpEvents()
        try loop.pumpEvents()
        #expect(app.startupError == nil)
        #expect(app.scales.count == 1)
        #expect(app.proposals.count == 1)
        #expect(app.proposals.first != app.target)
        #expect(app.sizes == [app.target])
        #expect(app.window?.surfaceSize == app.target)
    }
}
}
#endif
