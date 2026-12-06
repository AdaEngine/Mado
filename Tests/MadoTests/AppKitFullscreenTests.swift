#if os(macOS)
import AppKit
import Testing
@testable import Mado

extension AppKitTests {
@Suite @MainActor
struct AppKitFullscreenTests {
    @Test func gamePresentationReplacesAutoHideAndDisplaySnapshotsResolveNativeScreens() throws {
        let proposed: NSApplication.PresentationOptions = [.autoHideDock, .autoHideMenuBar, .fullScreen]
        #expect(AppKitWindow.fullscreenPresentation(proposed, borderlessGame: false) == proposed)
        #expect(AppKitWindow.fullscreenPresentation(proposed, borderlessGame: true) == [.hideDock, .hideMenuBar, .fullScreen])
        let display = try #require(Window.appKitDisplays().first)
        let native = try #require(display.appKitScreen)
        #expect(AppKitEventLoop.monitor(native) == display.monitor)
        var attributes = WindowAttributes(isVisible: false)
        attributes.appKit.borderlessGame = true
        let backend = AppKitWindow(attributes) { _ in }
        let window = Window(id: WindowID(), native: backend)
        defer { window.destroy() }
        #expect(try window.isAppKitBorderlessGame())
        try window.setAppKitBorderlessGame(false)
        #expect(try !window.isAppKitBorderlessGame())
    }

    @Test func simpleFullscreenRestoresWindowAndPresentationOnExitAndDestroy() throws {
        let app = NSApplication.shared
        let screen = try #require(NSScreen.screens.first)
        let presentation = app.presentationOptions
        let backend = AppKitWindow(WindowAttributes(isVisible: false)) { _ in }
        let window = Window(id: WindowID(), native: backend)
        defer { window.destroy() }
        backend.window.isMovable = false
        let frame = backend.window.frame
        let style = backend.window.styleMask
        let behavior = backend.window.collectionBehavior
        let insets = backend.view.additionalSafeAreaInsets
        #expect(window.setAppKitSimpleFullscreen(true))
        #expect(window.isAppKitSimpleFullscreen)
        #expect(backend.window.frame == screen.frame)
        #expect(!backend.window.styleMask.contains(.titled))
        #expect(!backend.window.styleMask.contains(.resizable))
        #expect(backend.window.collectionBehavior.contains(.fullScreenNone))
        #expect(!window.setAppKitSimpleFullscreen(true))
        backend.setFullscreen(true)
        #expect(!backend.exclusiveFullscreen.spaces.isTransitioning)
        #expect(window.setAppKitSimpleFullscreen(false))
        #expect(backend.window.frame == frame)
        #expect(backend.window.styleMask == style)
        #expect(backend.window.collectionBehavior == behavior)
        #expect(!backend.window.isMovable)
        #expect(backend.view.additionalSafeAreaInsets.top == insets.top)
        #expect(app.presentationOptions == presentation)
        #expect(window.setAppKitSimpleFullscreen(true))
        window.destroy()
        #expect(!window.isAppKitSimpleFullscreen)
        #expect(!window.setAppKitSimpleFullscreen(true))
        #expect(app.presentationOptions == presentation)
    }

    @Test func simpleFullscreenRejectsSpacesAndConcurrentOwner() {
        _ = NSApplication.shared
        let first = AppKitWindow(WindowAttributes(isVisible: false)) { _ in }
        let second = AppKitWindow(WindowAttributes(isVisible: false)) { _ in }
        defer { first.destroy(); second.destroy() }
        let window = Window(id: WindowID(), native: first)
        let other = Window(id: WindowID(), native: second)
        first.exclusiveFullscreen.spaces.willTransition(to: true)
        #expect(!window.setAppKitSimpleFullscreen(true))
        first.exclusiveFullscreen.spaces.cancel()
        #expect(window.setAppKitSimpleFullscreen(true))
        #expect(!other.setAppKitSimpleFullscreen(true))
        #expect(window.setAppKitSimpleFullscreen(false))
        #expect(other.setAppKitSimpleFullscreen(true))
    }

    @Test func spacesCoalescesRequestsAndWaitsForMatchingCompletion() {
        var spaces = AppKitSpacesFullscreenTransition()
        let toggle1 = spaces.request(false, isFullscreen: false)
        #expect(!toggle1)
        let toggle2 = spaces.request(true, isFullscreen: false)
        #expect(toggle2)
        #expect(spaces.isTransitioning)
        #expect(!spaces.allowsExclusiveEntry(isFullscreen: false))
        spaces.willTransition(to: true)
        let toggle3 = spaces.request(false, isFullscreen: false)
        #expect(!toggle3)
        let toggle4 = spaces.request(true, isFullscreen: false)
        #expect(!toggle4)
        let toggle5 = spaces.request(false, isFullscreen: false)
        #expect(!toggle5)
        #expect(spaces.didFinish(entering: false) == nil)
        #expect(spaces.isTransitioning)
        #expect(spaces.didFinish(entering: true) == false)
        #expect(!spaces.isTransitioning)
        #expect(!spaces.allowsExclusiveEntry(isFullscreen: true))
        let toggle6 = spaces.request(false, isFullscreen: true)
        #expect(toggle6)
        #expect(!spaces.allowsExclusiveEntry(isFullscreen: false))
        #expect(spaces.didFinish(entering: false) == nil)
        #expect(spaces.allowsExclusiveEntry(isFullscreen: false))
    }

    @Test func spacesFailureAndCancellationDiscardPendingWork() {
        var spaces = AppKitSpacesFullscreenTransition()
        spaces.willTransition(to: true) // initiated by the system, not the application
        let toggle7 = spaces.request(false, isFullscreen: false)
        #expect(!toggle7)
        spaces.didFail(entering: false)
        #expect(spaces.isTransitioning)
        spaces.didFail(entering: true)
        #expect(spaces.allowsExclusiveEntry(isFullscreen: false))
        #expect(spaces.didFinish(entering: true) == nil)
        spaces.willTransition(to: false)
        let toggle8 = spaces.request(true, isFullscreen: true)
        #expect(!toggle8)
        spaces.cancel()
        #expect(!spaces.isTransitioning)
        #expect(spaces.didFinish(entering: false) == nil)
    }

    @Test func spacesSuppressesQueuedRequestForReachedState() {
        var spaces = AppKitSpacesFullscreenTransition()
        let toggle9 = spaces.request(true, isFullscreen: false)
        #expect(toggle9)
        let toggle10 = spaces.request(true, isFullscreen: false)
        #expect(!toggle10)
        #expect(spaces.didFinish(entering: true) == nil)
        #expect(!spaces.isTransitioning)
    }

    enum Failure: Error, Equatable { case capture, apply, restore, release }

    @Test func failedCaptureDoesNotReleaseAnotherOwner() {
        var calls: [String] = []
        let transaction = AppKitDisplayCapture(capture: {
            calls.append("capture")
            throw Failure.capture
        }, apply: { calls.append("apply") }, restore: { calls.append("restore") }, release: { calls.append("release") })
        #expect(throws: Failure.capture) { try transaction.enter() }
        #expect(calls == ["capture"])
    }

    @Test func failedModeSwitchRestoresBeforeReleasing() {
        var calls: [String] = []
        let transaction = AppKitDisplayCapture(capture: { calls.append("capture") }, apply: {
            calls.append("apply")
            throw Failure.apply
        }, restore: { calls.append("restore") }, release: { calls.append("release") })
        #expect(throws: Failure.apply) { try transaction.enter() }
        #expect(calls == ["capture", "apply", "restore", "release"])
        #expect(!transaction.isCaptured)
    }

    @Test func restoreFailureStillReleasesAndCleanupIsIdempotent() throws {
        var calls: [String] = []
        let transaction = AppKitDisplayCapture(capture: {}, apply: {}, restore: {
            calls.append("restore")
            throw Failure.restore
        }, release: { calls.append("release") })
        try transaction.enter()
        #expect(throws: Failure.restore) { try transaction.exit() }
        try transaction.exit()
        #expect(calls == ["restore", "release"])
        #expect(!transaction.isCaptured)
    }

    @Test func failedSwitchRetainsBothErrorsAndAllowsReleaseRetry() throws {
        var releaseAttempts = 0
        var restores = 0
        let transaction = AppKitDisplayCapture(capture: {}, apply: { throw Failure.apply },
                                               restore: { restores += 1 }, release: {
            releaseAttempts += 1
            if releaseAttempts == 1 { throw Failure.release }
        })
        do {
            try transaction.enter()
            Issue.record("Expected the mode switch and rollback to fail")
        } catch let error as AppKitFullscreenRollbackError {
            #expect(error.modeSwitchError as? Failure == .apply)
            #expect(error.cleanupError as? Failure == .release)
        }
        #expect(transaction.isCaptured)
        try transaction.exit()
        #expect(!transaction.isCaptured)
        #expect(restores == 1)
        #expect(releaseAttempts == 2)
    }

    @Test func releaseRetryDoesNotSetTheSavedModeAgain() throws {
        var calls: [String] = []
        var releaseAttempts = 0
        let transaction = AppKitDisplayCapture(capture: {}, apply: {}, restore: {
            calls.append("restore")
        }, release: {
            calls.append("release")
            releaseAttempts += 1
            if releaseAttempts == 1 { throw Failure.release }
        })
        try transaction.enter()
        #expect(throws: Failure.release) { try transaction.exit() }
        try transaction.exit()
        #expect(calls == ["restore", "release", "release"])
    }

    @Test func releaseFailureCanBeRetried() throws {
        var releases = 0
        let transaction = AppKitDisplayCapture(capture: {}, apply: {}, restore: {}, release: {
            releases += 1
            if releases == 1 { throw Failure.release }
        })
        try transaction.enter()
        #expect(throws: Failure.release) { try transaction.exit() }
        #expect(transaction.isCaptured)
        try transaction.exit()
        #expect(!transaction.isCaptured)
    }
}
}
#endif
