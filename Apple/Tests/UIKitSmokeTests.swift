import XCTest
@testable import Mado
import UIKit

@MainActor
final class UIKitSmokeTests: XCTestCase {
    func testGesturesAreOptInAndDoNotCancelTouches() {
        let view = MadoUIKitView(frame: .zero)
        XCTAssertTrue(view.gestureRecognizers?.isEmpty ?? true)
        view.setGestures([.pinch, .rotation, .pan])
        view.setGestures([.pinch, .rotation, .pan])
        let recognizers = view.gestureRecognizers ?? []
        XCTAssertEqual(recognizers.count, 3)
        XCTAssertTrue(recognizers.allSatisfy { !$0.cancelsTouchesInView })
        if let first = recognizers.first, let last = recognizers.last {
            XCTAssertTrue(view.gestureRecognizer(first, shouldRecognizeSimultaneouslyWith: last))
        }
        view.setGestures([])
        XCTAssertTrue(view.gestureRecognizers?.isEmpty ?? true)
    }

    func testDoubleTapIsOptInAndIgnoresUnrelatedRecognizer() throws {
        final class Tap: UITapGestureRecognizer {
            func finish() { state = .recognized }
        }
        let view = MadoUIKitView(frame: .zero)
        var events: [WindowEvent] = []
        view.emitEvent = { events.append($0) }
        view.setGestures([.doubleTap])
        let tap = try XCTUnwrap(view.gestureRecognizers?.first as? UITapGestureRecognizer)
        XCTAssertEqual(tap.numberOfTapsRequired, 2)
        XCTAssertFalse(tap.cancelsTouchesInView)
        view.handleGesture(tap)
        let unrelated = Tap()
        unrelated.finish()
        view.handleGesture(unrelated)
        XCTAssertTrue(events.isEmpty)
        view.setGestures([])
        XCTAssertFalse(view.gestureRecognizers?.contains(tap) ?? false)
    }

    func testPencilContactLifecycleAndTilt() {
        let position = PhysicalPosition(x: 80, y: 40)
        let began = MadoUIKitView.pencilEvents(id: 5, phase: .started, position: position, pressure: 0.5,
                                              altitude: .pi / 4, azimuth: 0)
        XCTAssertEqual(began.map(\.phase), [.entered, .pressed])
        XCTAssertEqual(began.last?.id, 5)
        XCTAssertEqual(began.last?.position, position)
        XCTAssertEqual(began.last?.pressure, 0.5)
        XCTAssertEqual(began.last?.tiltX, 45)
        XCTAssertEqual(began.last?.tiltY, 0)
        let cases: [(TouchPhase, [PenPhase])] = [(.moved, [.moved]), (.ended, [.released, .left]), (.cancelled, [.canceled, .left])]
        for (phase, expected) in cases {
            XCTAssertEqual(MadoUIKitView.pencilEvents(id: 5, phase: phase, position: position, pressure: nil,
                                                     altitude: .pi / 2, azimuth: 0).map(\.phase), expected)
        }
    }

    func testIMECompositionUsesUTF8OffsetsAndCommitsOnlyOnce() throws {
        let view = MadoUIKitView(frame: .zero)
        let client: any UITextInput = view
        var events: [WindowEvent] = []
        view.emitEvent = { events.append($0) }
        let context = try IMESurroundingText("x🍎z", selection: 1..<5)
        view.updateUIKitContext(context)
        client.setMarkedText("🍏文", selectedRange: NSRange(location: 2, length: 1))
        let marked = try XCTUnwrap(client.markedTextRange)
        XCTAssertEqual(client.text(in: marked), "🍏文")
        XCTAssertEqual(events, [.ime(.preedit("🍏文", cursor: 4..<7))])
        view.updateUIKitContext(context)
        XCTAssertNotNil(client.markedTextRange)
        client.setMarkedText("日本", selectedRange: NSRange(location: 2, length: 0))
        client.unmarkText()
        client.unmarkText()
        XCTAssertNil(client.markedTextRange)
        XCTAssertEqual(view.imeText, "x日本z")
        XCTAssertEqual(events, [.ime(.preedit("🍏文", cursor: 4..<7)), .ime(.preedit("日本", cursor: 6..<6)), .ime(.commit("日本"))])
    }

    func testIMECancelAndGraphemeDeletePreserveContext() throws {
        let view = MadoUIKitView(frame: .zero)
        var events: [WindowEvent] = []
        view.emitEvent = { events.append($0) }
        view.updateUIKitContext(try IMESurroundingText("🍎", selection: 4..<4))
        view.setMarkedText("字", selectedRange: NSRange(location: 1, length: 0))
        view.suppressSoftDelete = true
        view.deleteBackward()
        XCTAssertEqual(view.imeText, "🍎")
        XCTAssertNil(view.markedTextRange)
        XCTAssertEqual(events, [.ime(.preedit("字", cursor: 3..<3)), .ime(.preedit("", cursor: nil))])
        view.suppressSoftDelete = false
        view.deleteBackward()
        XCTAssertEqual(events.last, .ime(.deleteSurrounding(beforeBytes: 4, afterBytes: 0)))
        XCTAssertEqual(view.imeText, "")
    }

    func testIMEReplacesArbitraryRangeUsingUTF8() throws {
        let view = MadoUIKitView(frame: .zero)
        var events: [WindowEvent] = []
        view.emitEvent = { events.append($0) }
        view.updateUIKitContext(try IMESurroundingText("🍎旧", selection: 7..<7))
        let start = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: 2))
        let range = try XCTUnwrap(view.textRange(from: start, to: view.endOfDocument))
        view.replace(range, withText: "新")
        XCTAssertEqual(events, [.uiKitTextReplacement(range: 4..<7, text: "新")])
        XCTAssertEqual(view.imeText, "🍎新")
    }

    func testGestureDeltaEndsAndCancelsWithoutLeakingState() {
        var delta = UIKitGestureDelta()
        XCTAssertNil(delta.update(.zero, state: .failed))
        XCTAssertEqual(delta.update(CGPoint(x: 10, y: 8), state: .began)?.1, .zero)
        XCTAssertEqual(delta.update(CGPoint(x: 15, y: 5), state: .changed)?.1, CGPoint(x: 5, y: -3))
        XCTAssertEqual(delta.update(.zero, state: .cancelled)?.1, CGPoint(x: -5, y: 3))
        XCTAssertNil(delta.update(.zero, state: .ended))
        XCTAssertEqual(delta.update(.zero, state: .began)?.0, .started)
        XCTAssertEqual(delta.update(CGPoint(x: 2, y: 3), state: .ended)?.0, .ended)
    }

    func testLayoutEmitsScaleAndResizeOnlyWhenChanged() {
        let view = MadoUIKitView(frame: CGRect(x: 0, y: 0, width: 100, height: 80))
        view.contentScaleFactor = 2
        var events: [WindowEvent] = []
        view.emitEvent = { events.append($0) }
        view.layoutSubviews()
        view.layoutSubviews()
        XCTAssertEqual(events.filter { if case .scaleFactorChanged = $0 { return true }; return false }.count, 1)
        XCTAssertEqual(events.filter { if case .surfaceResized = $0 { return true }; return false }.count, 1)
        XCTAssertTrue(events.contains(.surfaceResized(PhysicalSize(width: 200, height: 160))))
    }

    func testHardwareDeleteSuppressionAvoidsDuplicateSyntheticKeys() {
        let view = MadoUIKitView(frame: .zero)
        var events: [WindowEvent] = []
        view.emitEvent = { events.append($0) }
        view.suppressSoftDelete = true
        view.deleteBackward()
        XCTAssertTrue(events.isEmpty)
        view.suppressSoftDelete = false
        view.deleteBackward()
        XCTAssertEqual(events.count, 2)
    }

    func testTextInputDoesNotAssumeSingleByteForBackspace() {
        let view = MadoUIKitView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        var events: [WindowEvent] = []
        view.emitEvent = { events.append($0) }
        view.insertText("🍎")
        view.deleteBackward()
        XCTAssertTrue(events.contains(.ime(.commit("🍎"))))
        XCTAssertFalse(events.contains(.ime(.deleteSurrounding(beforeBytes: 1, afterBytes: 0))))
        let keys = events.compactMap { event -> KeyEvent? in
            if case .keyboardInput(let key) = event { return key }
            return nil
        }
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys.map(\.state), [.pressed, .released])
    }
}
