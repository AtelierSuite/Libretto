# Libretto

Word processor that opens and saves Word documents, Markdown, plain text, and source code, and opens Pages documents to share as Word documents.

- **Libretto** is the iOS and iPadOS app, in `Apple/Libretto`.
- **Libretto for Mac** is the native AppKit app, in `Apple/LibrettoMac`.
- **LibrettoEngine** (`com.tsubuzaki.Libretto.Engine`) is the framework both build on: the document model, reading and writing every file format, and laying documents out in pages and drawing them, in `Engine/LibrettoEngine`.
- **Libretto for the web** is the offline web app, with the engine compiled to WebAssembly, in `Web`. See [Web/README.md](Web/README.md) and [Web/PLAN.md](Web/PLAN.md).
- **Libretto for Windows** is the WinUI 3 app, with the engine compiled to a DLL, in `Windows`. See [Windows/README.md](Windows/README.md).

The engine is a Swift package (`Engine/Package.swift`) that the Xcode project, `Apple/Libretto.xcodeproj`, compiles in place, and the web and Windows builds depend on. `Engine/LibrettoBridge` is the interface those two drive it through.

The Apple apps use [SwiftDraw](https://github.com/swhitty/SwiftDraw) to render SVG pictures embedded in Word documents. Xcode resolves the pinned package when building LibrettoEngine.
