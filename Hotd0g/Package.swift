// swift-tools-version: 5.9
import PackageDescription

/// hotd0g (lostfnm/hotd0g) as a local SwiftPM package.
///
/// Same shape and same reason as `WorseQuery`: a small, self-contained
/// Objective-C library the app links directly, kept in its own directory
/// because it is GPL-3.0 (compatible with this app's AGPL-3.0) and because the
/// origin of the code has to stay obvious. See `README.md` here.
///
/// The package is deliberately narrower than the published PoC: it exposes one
/// capability the app needs — turn a path into a consumed sandbox extension —
/// plus the read-only facts used to decide whether that capability is still
/// there. The PoC's browser, sweep and probe screens are not carried over.
let package = Package(
    name: "Hotd0g",
    platforms: [
        // The escape covers iOS 15.0 – 27.3 (RC); the app's own floor is 17.0
        // and the bridge has to link into that app. The channel's version gate
        // lives in Swift (`ZeroDayEscape`), not here.
        .iOS("17.0"),
    ],
    products: [
        .library(
            name: "Hotd0g",
            targets: ["Hotd0g"]
        ),
    ],
    targets: [
        // Objective-C, not Swift: the whole primitive is an XPC round trip plus
        // a hand-serialized bookmark, and the bookmark is a binary TOC that
        // Swift would only obscure. SwiftPM generates the module map for
        // `include/`, so the app writes `import Hotd0g` and calls the C
        // functions directly — identical for the SwiftPM (xtool) and Xcode
        // builds, no bridging header.
        .target(
            name: "Hotd0g",
            path: "Sources/Hotd0g",
            publicHeadersPath: "include",
            cSettings: [
                // The sources are ARC: they store blocks and framework objects
                // in statics, which without ARC would need manual copies.
                // Same flag KernelDirect uses for its Objective-C target.
                .unsafeFlags(["-fobjc-arc"]),
            ]
        ),
    ],
    cLanguageStandard: .gnu11
)
