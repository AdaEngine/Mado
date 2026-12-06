# AppKit-specific windowing extensions

## Context

The shared Mado API uses `ApplicationHandler` for native event delivery. AppKit exposes display capture, cursor association, window chrome, and pasteboard operations that do not have equivalent semantics on all Mado platforms.

## Decision

Add macOS-only options, window extensions, and event cases rather than implying universal support or adding a separate dispatch loop. Preserve existing `setFullscreen(Bool)`, cursor icons and file-drop events. AppKit window shutdown owns the cleanup of resources such as cursor association and exclusive display modes. Report unsupported operations instead of silently substituting different behavior.

## Consequences

Existing cross-platform callers need not opt in. Code using platform extensions must be compiled conditionally; exhaustive macOS event switches may need to handle new cases. State-machine and mapping tests can run without changing the display mode or moving the operator's pointer. Native transitions, IME candidate positioning, multi-display coordinates and inter-app drag require separate interactive checks.
