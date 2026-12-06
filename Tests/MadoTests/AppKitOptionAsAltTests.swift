#if os(macOS)
import AppKit
import Testing
@testable import Mado

extension AppKitTests {
@Suite @MainActor
struct AppKitOptionAsAltTests {
    private func key(_ flags: NSEvent.ModifierFlags, type: NSEvent.EventType = .keyDown, repeatKey: Bool = false) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: type, location: .init(x: 2, y: 3), modifierFlags: flags,
            timestamp: 42, windowNumber: 0, context: nil, characters: "å", charactersIgnoringModifiers: "a",
            isARepeat: repeatKey, keyCode: 0))
    }

    @Test func optionRewritesOnlySelectedSidesWithoutControlOrCommand() throws {
        let left = NSEvent.ModifierFlags(rawValue: 0x20)
        let right = NSEvent.ModifierFlags(rawValue: 0x40)
        let cases: [(AppKitOptionAsAlt, NSEvent.ModifierFlags, Bool)] = [
            (.none, [.option, left], false), (.onlyLeft, [.option, left], true),
            (.onlyLeft, [.option, right], false), (.onlyRight, [.option, right], true),
            (.onlyRight, [.option, left], false), (.onlyLeft, [.option, left, right], true),
            (.both, [.option], true), (.both, [], false),
            (.both, [.option, .control], false), (.onlyRight, [.option, right, .command], false),
        ]
        for (mode, flags, rewrites) in cases {
            let original = try key(flags, repeatKey: true)
            let result = AppKitSurface.eventForOptionAsAlt(original, mode: mode)
            #expect(result.characters == (rewrites ? "a" : "å"))
            #expect(result.charactersIgnoringModifiers == "a")
            #expect(result.modifierFlags == flags)
            #expect(result.keyCode == original.keyCode)
            #expect(result.isARepeat)
            #expect(result.locationInWindow == original.locationInWindow)
            #expect(result.timestamp == original.timestamp)
        }
    }

    @Test func configuredOptionFlowsThroughWindowKeyboardAndTextEvents() throws {
        _ = NSApplication.shared
        var attributes = WindowAttributes(isVisible: false)
        attributes.appKit.optionAsAlt = .onlyLeft
        var events: [WindowEvent] = []
        let backend = AppKitWindow(attributes) { events.append($0) }
        let window = Window(id: WindowID(), native: backend)
        defer { window.destroy() }
        let flags: NSEvent.ModifierFlags = [.option, .init(rawValue: 0x20)]
        #expect(try window.appKitOptionAsAlt() == .onlyLeft)
        backend.view.keyDown(with: try key(flags))
        backend.view.keyUp(with: try key(flags, type: .keyUp))
        let keys = events.compactMap { event -> KeyEvent? in
            if case .keyboardInput(let key) = event { return key }
            return nil
        }
        #expect(keys.map(\.state) == [.pressed, .released])
        #expect(keys.map(\.logicalKey) == [.character("a"), .character("a")])
        #expect(keys.first?.modifiers.contains(.alt) == true)
        #expect(events.contains(.textInput("a")))
        #expect(!events.contains(.textInput("å")))
        try window.setAppKitOptionAsAlt(.none)
        events.removeAll()
        backend.view.keyDown(with: try key(flags))
        #expect(events.contains(.textInput("å")))
        window.destroy()
        #expect(throws: MadoError.self) { try window.setAppKitOptionAsAlt(.both) }
    }
}
}
#endif
