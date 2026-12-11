# Sidecar touch review (platform 27)

Use only when reviewing a native Mac app’s interaction on the documented Sidecar touch environment. [TN3212](https://developer.apple.com/documentation/technotes/tn3212-adopting-gesture-recognizers-for-sidecar-touch-support), checked 2026-09-12, describes iPadOS 27 Sidecar direct-touch input through gesture recognizers.

Look for custom interactions implemented solely by mouse event loops or event monitors: those paths do not receive direct touches. Inspect recognizers along the hit-tested view’s ancestor chain and occluding sibling views. A transparent view can still intercept hit testing; calling `super.mouseDown` does not forward the interaction to a sibling underneath.

Review custom controls that infer the triggering event from `NSApplication.currentEvent`; the technote documents action-timing differences. Confirm the documented API and actual control behavior before proposing a fix. Check gesture competition with scrolling and preserve keyboard/pointer behavior.

Report code patterns as compatibility risks until the affected interaction is reproduced. Validate with the supported Mac/iPad Sidecar configuration, or explicitly state that direct touch was not tested. This is not a universal App Store rejection rule or a reason to apply AppKit configuration to Catalyst. Route native implementation to `build-macos-apps:appkit-interop` when installed.
