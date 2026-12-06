#if os(macOS)
import AppKit
import Testing
@testable import Mado

@MainActor
struct AppKitCursorTests {
    @Test func lockIsExclusiveAndFocusLossReleasesAssociation() throws {
        var firstCalls: [Bool] = []
        var secondCalls: [Bool] = []
        let first = AppKitCursorControl { firstCalls.append($0); return .success }
        let second = AppKitCursorControl { secondCalls.append($0); return .success }
        defer { first.releaseGrab(); second.releaseGrab() }
        #expect(throws: MadoError.self) { try first.setGrab(.confined, isKey: true) }
        #expect(throws: MadoError.self) { try first.setGrab(.locked, isKey: false) }
        try first.setGrab(.locked, isKey: true)
        try first.setGrab(.locked, isKey: true)
        #expect(firstCalls == [false])
        try second.setGrab(.none, isKey: false)
        #expect(throws: MadoError.self) { try second.setGrab(.locked, isKey: true) }
        #expect(secondCalls.isEmpty)
        first.releaseGrab()
        first.releaseGrab()
        #expect(firstCalls == [false, true])
        try second.setGrab(.locked, isKey: true)
        try second.setGrab(.none, isKey: false)
        #expect(secondCalls == [false, true])
    }

    @Test func validatesCursorHotspotAndPreservesNativeCoordinates() throws {
        let image = try WindowImage(size: PhysicalSize(width: 3, height: 2), rgba: [UInt8](repeating: 255, count: 24))
        #expect(throws: MadoError.self) { try AppKitCursorControl.makeCursor(image, hotspot: .init(x: -1, y: 0)) }
        #expect(throws: MadoError.self) { try AppKitCursorControl.makeCursor(image, hotspot: .init(x: 0, y: 2)) }
        let cursor = try AppKitCursorControl.makeCursor(image, hotspot: .init(x: 2, y: 1))
        #expect(cursor.hotSpot == NSPoint(x: 2, y: 1))
        #expect(cursor.image.size == NSSize(width: 3, height: 2))
    }

    @Test func convertsDesktopCoordinatesWithoutClampingSecondaryDisplays() {
        let point = AppKitCursorControl.quartzPoint(NSPoint(x: -400, y: 1450), desktopTop: 1080)
        #expect(point == CGPoint(x: -400, y: -370))
    }
}
#endif
