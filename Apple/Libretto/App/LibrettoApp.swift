import LibrettoEngine
import SwiftUI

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
