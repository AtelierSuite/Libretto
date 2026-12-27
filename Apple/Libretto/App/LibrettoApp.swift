import LibrettoEngine
import SwiftUI
import UniformTypeIdentifiers

#if DEBUG && ATELIER_SCREENSHOTS && targetEnvironment(simulator)
@main
struct LibrettoApp: App {
    @State private var document: LibrettoDocument
    private let source: URL

    init() {
        guard Bundle.main.object(forInfoDictionaryKey: "AtelierScreenshotBuild") as? Bool == true,
              let name = UserDefaults.standard.string(forKey: "ScreenshotDocument"),
              name == (name as NSString).lastPathComponent,
              !name.hasPrefix(".") else { fatalError("Run capture.sh to stage a sample document") }
        let url = URL.cachesDirectory.appending(path: "ScreenshotSamples").appending(path: name)
        source = url
        do {
            let type: UTType = url.pathExtension == "docx" ? .openXMLDocument : .swiftSource
            let file = try FileWrapper(url: url, options: .immediate)
            let model = try DocumentFile.read(file, contentType: type)
            _document = State(initialValue: LibrettoDocument(document: model))
        } catch {
            fatalError("Cannot read the sample document: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                DocumentView(document: $document, fileName: source.lastPathComponent, isEditable: true)
                    .navigationTitle(source.deletingPathExtension().lastPathComponent)
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
    }
}
#else
@main
struct LibrettoApp: App {
    var body: some Scene {
        DocumentGroup(newDocument: LibrettoDocument()) { configuration in
            DocumentView(
                document: configuration.$document, fileName: configuration.fileURL?.lastPathComponent,
                isEditable: configuration.isEditable
            )
            .documentOnScreen(configuration.document.document, at: configuration.fileURL)
        }

        DocumentGroupLaunchScene(Text(verbatim: "")) {
            NewDocumentButton("Launch.NewDocument")
        } background: {
            LaunchBackground()
        } backgroundAccessoryView: { geometry in
            LaunchText(geometry: geometry)
        }
    }
}
#endif
