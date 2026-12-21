// swift-tools-version:6.0
//
// The Libretto engine: the document model and reading and writing every file
// format, with page layout and drawing on Apple platforms. Shared by the Apple
// apps (whose Xcode project compiles this folder directly), the web app
// (Web/engine, which depends on this package and builds it for WebAssembly)
// and the Windows app (Windows, which builds LibrettoCore as a DLL).
//
// LibrettoBridge is the engine behind a small C interface: an editing session
// driven by JSON requests, for hosts that aren't written in Swift.

import PackageDescription

let package = Package(
    name: "LibrettoEngine",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "LibrettoEngine", targets: ["LibrettoEngine"]),
        .library(name: "LibrettoBridge", targets: ["LibrettoBridge"]),
        .library(name: "LibrettoCore", type: .dynamic, targets: ["LibrettoBridge"]),
    ],
    targets: [
        .target(
            name: "LibrettoEngine",
            path: "LibrettoEngine",
            // Compiled into the Apple framework by Xcode; the web app loads
            // the same strings as JSON instead.
            exclude: ["Localizable.xcstrings", "Fonts"]
        ),
        .target(
            name: "LibrettoBridge",
            dependencies: ["LibrettoEngine"],
            path: "LibrettoBridge"
        ),
    ]
)
