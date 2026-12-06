# macOS parity with winit

Reference: `winit` at `733d415cc3501435f889ba47f91ca2e341a41635`, in particular `winit-appkit` and the shared positioner. This compares behavior, not Rust API signatures. Mado uses Swift and `ApplicationHandler` throughout.

| Area | Mado implementation | Verification boundary |
| --- | --- | --- |
| Event loop | Run and pump, wake proxy, window lifecycle, local AppKit device events | Wake and repeated pump sessions tested; no claim of independent raw HID input |
| Geometry and scale | Backing-pixel measurements, live resize increments, safe-area query, scale size negotiation | Initial negotiation through the public handler tested; no physical mixed-DPI transition tested |
| Window roles | Child popups and dialogs, sheets, anchor/gravity with flip/slide/resize | Child ownership, offsets and placement math tested; sheet lifecycle and live keyboard focus not verified end to end |
| Presentation | Spaces, simple and exclusive fullscreen; appearance, visual effects, panel and titlebar options | Transition state and restoration tested; realtime Spaces and Quartz display capture not verified |
| Input | Option-as-Alt, cursor shape/visibility/lock, AppKit text input | Backend and state tests; physical keyboard and native IME workflows not verified end to end |
| Transfer | Typed clipboard and incoming/outgoing drag | Pasteboard and action selection tested; native cross-app drag/drop not verified |

## Remaining differences and checks

- General winit event-loop integration and placement APIs are not fully equivalent. For example, Mado does not expose winit's external event-loop provider contract, and popup keyboard mode and modal sheet behavior need native tests.
- `ApplicationHandler.appKitSurfaceSizeForScaleChange` is a synchronous return-value API, not winit's event-scoped writer. Real backing changes between displays, including resize and redraw order, need hardware validation.
- `setAppKitContentProtected` maps to the legacy AppKit sharing setting and is not a screen capture guarantee. `disallowHiDPI` is the legacy OpenGL surface preference and does not change Metal drawable sizing.
- Programmatic drag-resize and confined cursors are not supported by the reference AppKit backend either. Dead-key reset, per-window icons, window menu and pre-present notification are no-ops upstream on macOS.
- Verify real Spaces transitions, exclusive display capture and recovery, mixed-scale display moves, Finder drags in both directions, IME candidate positioning and composition, and popup/sheet behavior before claiming full behavioral parity.
