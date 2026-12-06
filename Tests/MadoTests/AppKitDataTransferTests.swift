#if os(macOS)
import AppKit
import Testing
@testable import Mado

@MainActor
struct AppKitDataTransferTests {
    @Test func nativePasteboardRoundTripsFileAndTextAndHonorsByteLimit() throws {
        let file = URL(fileURLWithPath: "/tmp/Mado Test #1.txt")
        let text = "Mado 👋"
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let offered = [try AppKitDragItem.file(file), .text(text),
                       AppKitDragItem(representations: ["org.adaengine.mado.custom": Data([1, 2, 3])])]
        let writers = try AppKitDragDestination.pasteboardItems(offered)
        try #require(board.writeObjects(writers))
        let snapshot = try #require(AppKitDragDestination.snapshot(board, formats: [.fileURL, .string]))
        #expect(snapshot == Array(offered.prefix(2)))
        let custom = NSPasteboard.PasteboardType("org.adaengine.mado.custom")
        #expect(AppKitDragDestination.snapshot(board, formats: [.fileURL, .string, custom]) == offered)
        #expect(AppKitDragDestination.filePaths(snapshot) == [file.path])
        #expect(AppKitDragDestination.snapshot(board, formats: [.fileURL, .string], limit: 1) == nil)
    }

    @Test func surfaceRequestsPeriodicDragUpdates() {
        let surface = AppKitSurface(frame: NSRect(x: 0, y: 0, width: 40, height: 40)) { _ in }
        #expect(surface.wantsPeriodicDraggingUpdates())
    }

    @Test func genericMapsToCopyAndPrivateRequiresExplicitAcceptance() {
        typealias Resolution = AppKitDragDestination.Resolution
        #expect(Resolution.automatic.action(from: .generic) == .copy)
        #expect(AppKitDragAction.copy.acceptedOperation(from: .generic) == .generic)
        #expect(Resolution.automatic.action(from: .private) == nil)
        #expect(Resolution.explicit(.private).action(from: .private) == .private)
    }

    @Test func incomingActionCannotPromiseDestructiveMoveByDefault() {
        typealias Resolution = AppKitDragDestination.Resolution
        #expect(Resolution.automatic.action(from: [.copy, .move]) == .copy)
        #expect(Resolution.automatic.action(from: .move) == nil)
        #expect(Resolution.explicit(.move).action(from: [.copy, .move]) == .move)
        #expect(Resolution.explicit(.link).action(from: .copy) == nil)
        #expect(Resolution.explicit(nil).action(from: .copy) == nil)
    }
}
#endif
