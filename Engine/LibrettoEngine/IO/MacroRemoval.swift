import Foundation

extension WordDocument {
    /// The same document as a plain `.docx`: the VBA project and everything
    /// pointing at it taken out, and the main part typed as a macro-free one.
    ///
    /// Libretto never runs macros; this is for saving a `.docm` as a `.docx`,
    /// which Word refuses to open if it still declares a macro project.
    public var withoutMacros: WordDocument {
        guard hasMacros else { return self }
        var copy = self
        var parts = package.parts
        func macroPart(_ path: String) -> Bool {
            let name = path.lowercased().split(separator: "/").last ?? ""
            return ["vbaproject.bin", "vbaproject.bin.rels", "vbadata.xml", "vbaprojectsignature.bin",
                    "vbaprojectsignatureagile.bin", "vbaprojectsignaturev3.bin"].contains(name)
        }
        for path in parts.keys where macroPart(path) { parts[path] = nil }

        let relationshipsPath = DOCXPaths.relationshipsPath(for: package.documentPath)
        if let data = parts[relationshipsPath], let root = try? XMLLite.parse(data) {
            for link in root.children where link.attribute("Type")?.lowercased().hasSuffix("/vbaproject") == true {
                root.removeChild(link)
            }
            if let xml = XMLLite.serialize(root) { parts[relationshipsPath] = Data(xml.utf8) }
        }
        if let data = parts["[Content_Types].xml"], let root = try? XMLLite.parse(data) {
            for entry in root.children {
                let type = entry.attribute("ContentType")?.lowercased() ?? ""
                if macroPart(entry.attribute("PartName") ?? "") || type.contains("vbaproject") || type.contains("vbadata") {
                    root.removeChild(entry)
                } else if type == "application/vnd.ms-word.document.macroenabled.main+xml" {
                    entry.setAttribute("ContentType", "application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml")
                }
            }
            if let xml = XMLLite.serialize(root) { parts["[Content_Types].xml"] = Data(xml.utf8) }
        }
        copy.package.parts = parts
        copy.package.relationships = package.relationships.filter { !$0.value.type.lowercased().hasSuffix("/vbaproject") }
        copy.unsupportedFeatures.features.remove(.macros)
        return copy
    }
}
