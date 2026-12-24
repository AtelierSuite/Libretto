import SwiftUI

struct AttributionsSettingsPane: View {
    /// Each is also the name of its licence's text file.
    static let packages = ["MCP Swift SDK", "swift-crypto", "swift-log", "swift-system", "SwiftDraw", "Yams"]

    @Environment(\.openURL) private var openURL
    @State private var selection: String? = packages.first

    static func license(of package: String) -> String {
        guard let url = Bundle.main.url(forResource: package, withExtension: "txt") else { return "" }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                List(Self.packages, id: \.self, selection: $selection) { Text(verbatim: $0) }
                    .listStyle(.sidebar)
                    .scrollContentBackground(.hidden)
                    .background(.fill.quinary, in: .rect(cornerRadius: 10))
                    .frame(width: 200)
                ScrollView {
                    Text(verbatim: selection.map(Self.license) ?? "")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
                .id(selection)
                .background(.fill.quinary, in: .rect(cornerRadius: 10))
            }
            Button {
                openURL(AppDelegate.sourceCode)
            } label: {
                Label { Text(verbatim: "GitHub") } icon: { Image(systemName: "chevron.left.forwardslash.chevron.right") }
            }
        }
        .padding(20)
        .frame(width: 680, height: 440)
    }
}
