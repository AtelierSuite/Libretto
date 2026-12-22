import Foundation

enum DiagramLayout {
    private struct Node {
        var shape: ShapeSpec
        var children: [Int] = []
        var depth = 0
        var column = 0.0
    }

    static func shapes(data: XMLElement, layout: XMLElement?, colors: XMLElement?) -> [ShapeSpec] {
        let points = data.firstChild(named: "ptLst")?.children(named: "pt") ?? []
        let styles = colors?.children(named: "styleLbl") ?? []
        let palette = (styles.first { $0.attribute("name") == "node0" } ?? styles.first)?
            .firstChild(named: "fillClrLst")?.children.compactMap(DrawingObjectReader.color(for:)) ?? []
        var nodes: [Node] = []
        var byID: [String: Int] = [:]
        var rootIDs: Set<String> = []
        var layoutID = layout?.attribute("uniqueId") ?? ""
        for point in points {
            let type = point.attribute("type") ?? "node"
            if type == "doc" {
                if let id = point.attribute("modelId") { rootIDs.insert(id) }
                if layoutID.isEmpty { layoutID = point.firstChild(named: "prSet")?.attribute("loTypeId") ?? "" }
            }
            guard type == "node" || type == "asst", let body = point.firstChild(named: "t") else { continue }
            let text = body.children(named: "p").map { DrawingObjectReader.descendants("t", in: $0).map(\.text).joined() }.joined(separator: "\n")
            guard !text.trimmed.isEmpty else { continue }
            if let id = point.attribute("modelId"), byID[id] == nil { byID[id] = nodes.count }
            let properties = point.firstChild(named: "spPr")
            let fill = DrawingObjectReader.color(in: properties?.firstChild(named: "solidFill"))
            let geometry = properties?.firstChild(named: "prstGeom")?.attribute("prst") ?? "roundRect"
            let color = DrawingObjectReader.descendant("rPr", in: body)?.firstChild(named: "solidFill")
            nodes.append(Node(shape: ShapeSpec(geometry: geometry, fillHex: fill, lineHex: nil, text: text,
                                               textColorHex: DrawingObjectReader.color(in: color), originalText: text)))
        }
        guard !nodes.isEmpty else { return [] }
        let connections = data.firstChild(named: "cxnLst")?.children(named: "cxn") ?? []
        var children: [Int: [(order: Int, index: Int)]] = [:]
        var parent: [Int: Int] = [:]
        for link in connections where link.attribute("type") ?? "parOf" == "parOf" {
            guard let from = link.attribute("srcId"), let to = link.attribute("destId"), let child = byID[to],
                  let source = byID[from] ?? (rootIDs.contains(from) ? -1 : nil), source != child, parent[child] == nil else { continue }
            parent[child] = source
            children[source, default: []].append((Int(link.attribute("srcOrd") ?? "") ?? Int.max, child))
        }
        func ordered(_ index: Int) -> [Int] {
            (children[index] ?? []).sorted { ($0.order, $0.index) < ($1.order, $1.index) }.map(\.index)
        }
        var visited: Set<Int> = []
        var order: [Int] = []
        let roots = ordered(-1) + nodes.indices.filter { parent[$0] == nil }
        for root in roots + Array(nodes.indices) where !visited.contains(root) {
            var stack = [(root, -1)]
            while let (index, previous) = stack.popLast() {
                guard visited.insert(index).inserted else { continue }
                if previous >= 0 {
                    let depth = nodes[previous].depth + 1
                    nodes[index].depth = depth
                    nodes[previous].children.append(index)
                }
                order.append(index)
                for child in ordered(index).reversed() { stack.append((child, index)) }
            }
        }
        let algorithms = layout.map { DrawingObjectReader.descendants("alg", in: $0).compactMap { $0.attribute("type") } } ?? []
        let name = layoutID.lowercased()
        let cycle = name.contains("cycle") || algorithms.first == "cycle"
        let hierarchy = algorithms.contains("hierRoot") || name.contains("hierarchy") || name.contains("orgchart")
        let process = !hierarchy && (name.contains("process") || name.contains("chevron") || algorithms.first == "lin")
        let tree = hierarchy || nodes.contains { !$0.children.isEmpty }
        let params = layout.map { DrawingObjectReader.descendants("param", in: $0) } ?? []
        let direction = params.first { $0.attribute("type") == "linDir" }?.attribute("val") ?? (name.contains("vertical") ? "fromT" : "fromL")
        let columns = max(1, Int(ceil(sqrt(Double(nodes.count)))))
        var leaf = 0.0
        for index in order where nodes[index].children.isEmpty {
            nodes[index].column = leaf
            leaf += 1
        }
        for index in order.reversed() {
            let list = nodes[index].children
            if let first = list.first, let last = list.last {
                let middle = (nodes[first].column + nodes[last].column) / 2
                nodes[index].column = middle
            }
        }
        for (i, index) in order.enumerated() {
            let node = nodes[index]
            var shape = node.shape
            if shape.fillHex == nil { shape.fillHex = palette.isEmpty ? "4472C4" : palette[i % palette.count] }
            if shape.textColorHex == nil { shape.textColorHex = contrast(shape.fillHex) }
            let x, y: Double
            if cycle && nodes.count > 1 {
                let angle = 2 * Double.pi * Double(i) / Double(nodes.count)
                let radius = max(1, 0.55 / sin(Double.pi / Double(nodes.count)))
                x = 144 * radius * (1 + sin(angle))
                y = 84 * radius * (1 - cos(angle))
            } else if process {
                let step = direction == "fromR" || direction == "fromB" ? order.count - 1 - i : i
                let vertical = direction == "fromT" || direction == "fromB"
                x = vertical ? 0 : Double(step) * 148
                y = vertical ? Double(step) * 80 : 0
            } else if tree {
                x = node.column * 140
                y = Double(node.depth) * 88
            } else {
                x = Double(i % columns) * 128
                y = Double(i / columns) * 60
            }
            shape.frame = ShapeFrame(x: x, y: y, width: 120, height: 52)
            nodes[index].shape = shape
        }
        var connectors: [ShapeSpec] = []
        func line(_ x: Double, _ y: Double, _ width: Double, _ height: Double, arrow: Bool = false) {
            var shape = ShapeSpec(geometry: "line", fillHex: nil, lineHex: "526D94", lineWidth: 2)
            shape.frame = ShapeFrame(x: min(x, x + width), y: min(y, y + height), width: max(0.1, abs(width)), height: max(0.1, abs(height)))
            shape.flipsHorizontally = width < 0
            shape.flipsVertically = height < 0
            if arrow { shape.lineEnd = ShapeLineEnd(kind: .triangle, width: 4, length: 4) }
            connectors.append(shape)
        }
        func join(_ a: Int, _ b: Int) {
            guard let first = nodes[a].shape.frame, let last = nodes[b].shape.frame else { return }
            let dx = last.x - first.x, dy = last.y - first.y
            let extent = max(abs(dx) / first.width, abs(dy) / first.height)
            guard extent > 1 else { return }
            let fraction = 0.5 / extent
            let x = first.x + first.width / 2 + dx * fraction
            let y = first.y + first.height / 2 + dy * fraction
            line(x, y, dx * (1 - 2 * fraction), dy * (1 - 2 * fraction), arrow: true)
        }
        if process || cycle {
            for (a, b) in zip(order, order.dropFirst()) { join(a, b) }
            if cycle && order.count > 1 { join(order.last!, order[0]) }
        } else if tree {
            for i in order {
                let frames = nodes[i].children.compactMap { nodes[$0].shape.frame }
                guard let parent = nodes[i].shape.frame, let first = frames.first, let last = frames.last else { continue }
                let center = parent.x + parent.width / 2
                let bottom = parent.y + parent.height
                let middle = (bottom + first.y) / 2
                line(center, bottom, 0, middle - bottom)
                if first.x < last.x { line(first.x + first.width / 2, middle, last.x - first.x, 0) }
                for child in frames { line(child.x + child.width / 2, middle, 0, child.y - middle) }
            }
        }
        return connectors + order.map { nodes[$0].shape }
    }

    private static func contrast(_ color: String?) -> String {
        guard let color, let rgb = Int(color, radix: 16), (0...0xffffff).contains(rgb) else { return "FFFFFF" }
        let light = 299 * (rgb >> 16) + 587 * ((rgb >> 8) & 255) + 114 * (rgb & 255)
        return light >= 150000 ? "202020" : "FFFFFF"
    }
}
