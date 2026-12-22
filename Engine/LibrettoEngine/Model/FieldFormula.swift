import Foundation

struct FieldFormula {
    private var input: Substring
    private let bookmarks: [String: String]

    typealias Reference = (String, String?, Bool) -> [Double]?
    private let reference: Reference?

    private init(_ expression: String, bookmarks: [String: String], reference: Reference?) {
        self.reference = reference
        input = expression[...]
        self.bookmarks = bookmarks
    }

    static func evaluate(_ expression: String, bookmarks: [String: String], reference: Reference? = nil) -> String? {
        guard expression.utf8.count <= 4096 else { return nil }
        var parser = FieldFormula(expression, bookmarks: bookmarks, reference: reference)
        guard let result = parser.expression(depth: 0), result.isFinite else { return nil }
        parser.spaces()
        guard parser.input.isEmpty else { return nil }
        if let integer = Int64(exactly: result) { return String(integer) }
        return String(result)
    }

    private mutating func spaces() {
        while input.first?.isWhitespace == true { input.removeFirst() }
    }

    private mutating func take(_ symbol: Character) -> Bool {
        spaces()
        guard input.first == symbol else { return false }
        input.removeFirst()
        return true
    }

    private mutating func expression(depth: Int, minimum: Int = 0) -> Double? {
        guard depth < 32, var value = primary(depth: depth) else { return nil }
        while true {
            spaces()
            guard let op = input.first else { return value }
            let precedence: Int
            switch op {
            case "=", "<", ">": precedence = 0
            case "+", "-": precedence = 1
            case "*", "/": precedence = 2
            case "^": precedence = 3
            default: return value
            }
            if precedence < minimum { return value }
            input.removeFirst()
            var operation = String(op)
            if (op == "<" || op == ">") && (input.first == "=" || (op == "<" && input.first == ">")) {
                operation.append(input.removeFirst())
            }
            guard let rhs = expression(depth: depth + 1, minimum: op == "^" ? precedence : precedence + 1) else { return nil }
            switch operation {
            case "=": value = value == rhs ? 1 : 0
            case "<>": value = value != rhs ? 1 : 0
            case "<": value = value < rhs ? 1 : 0
            case ">": value = value > rhs ? 1 : 0
            case "<=": value = value <= rhs ? 1 : 0
            case ">=": value = value >= rhs ? 1 : 0
            case "+": value += rhs
            case "-": value -= rhs
            case "*": value *= rhs
            case "/": value /= rhs
            default: value = pow(value, rhs)
            }
            guard value.isFinite else { return nil }
        }
    }

    private mutating func aggregateReference() -> [Double]? {
        guard let reference else { return nil }
        spaces()
        let start = input.prefix { $0.isLetter || $0.isNumber }
        guard start.first?.isLetter == true else { return nil }
        input = input.dropFirst(start.count)
        var end: String?
        if take(":") {
            spaces()
            let last = input.prefix { $0.isLetter || $0.isNumber }
            guard !last.isEmpty else { return nil }
            end = String(last)
            input = input.dropFirst(last.count)
        }
        spaces()
        guard input.first == "," || input.first == ";" || input.first == ")" else { return nil }
        guard end != nil || bookmarks[String(start)] == nil else { return nil }
        return reference(String(start), end, true)
    }

    private mutating func primary(depth: Int) -> Double? {
        let negative = take("-")
        if !negative { _ = take("+") }
        spaces()
        let value: Double
        if take("(") {
            guard let nested = expression(depth: depth + 1), take(")") else { return nil }
            value = nested
        } else if input.first?.isLetter == true {
            let name = String(input.prefix { $0.isLetter || $0.isNumber || $0 == "_" })
            input.removeFirst(name.count)
            if take("(") {
                if name.uppercased() == "DEFINED" {
                    spaces()
                    let key = input.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
                    guard !key.isEmpty else { return nil }
                    input = input.dropFirst(key.count)
                    guard take(")") else { return nil }
                    let defined = bookmarks[String(key)] != nil
                    return (defined ? (negative ? -1.0 : 1.0) : 0) / (take("%") ? 100 : 1)
                }
                let aggregate = ["SUM", "AVERAGE", "COUNT", "PRODUCT", "MIN", "MAX"].contains(name.uppercased())
                var values: [Double] = []
                repeat {
                    let saved = input
                    if aggregate, let group = aggregateReference() {
                        values.append(contentsOf: group)
                    } else {
                        input = saved
                        guard let argument = expression(depth: depth + 1) else { return nil }
                        values.append(argument)
                    }
                } while take(",") || take(";")
                guard take(")") else { return nil }
                switch name.uppercased() {
                case "IF" where values.count == 3: value = values[0] != 0 ? values[1] : values[2]
                case "AND" where values.count == 2: value = values.allSatisfy { $0 != 0 } ? 1 : 0
                case "OR" where values.count == 2: value = values.contains { $0 != 0 } ? 1 : 0
                case "NOT" where values.count == 1: value = values[0] == 0 ? 1 : 0
                case "MOD" where values.count == 2 && values[1] != 0:
                    value = values[0] - floor(values[0] / values[1]) * values[1]
                case "SIGN" where values.count == 1: value = values[0] == 0 ? 0 : values[0] > 0 ? 1 : -1
                case "SUM": value = values.reduce(0, +)
                case "AVERAGE": value = values.reduce(0, +) / Double(values.count)
                case "PRODUCT": value = values.isEmpty ? 0 : values.reduce(1, *)
                case "MIN": value = values.min() ?? 0
                case "MAX": value = values.max() ?? 0
                case "COUNT": value = Double(values.count)
                case "ABS" where values.count == 1: value = abs(values[0])
                case "INT" where values.count == 1: value = values[0].rounded(.towardZero)
                case "ROUND" where values.count == 2 && abs(values[1]) <= 15:
                    let scale = pow(10.0, values[1].rounded(.towardZero))
                    value = (values[0] * scale).rounded() / scale
                default: return nil
                }
            } else {
                if let raw = bookmarks[name], let number = Double(raw) {
                    value = number
                } else if let cells = reference?(name, nil, false), cells.count == 1 {
                    value = cells[0]
                } else {
                    return nil
                }
            }
        } else {
            let raw = input.prefix { $0.isNumber || $0 == "." }
            guard let number = Double(raw) else { return nil }
            input = input.dropFirst(raw.count)
            value = number
        }
        guard value.isFinite else { return nil }
        return (negative ? -value : value) / (take("%") ? 100 : 1)
    }
}

extension Fields {
    static func conditional(_ arguments: [String]) -> String? {
        guard arguments.count >= 4, !arguments[0].contains("{"), !arguments[2].contains("{") else { return nil }
        let left = arguments[0], right = arguments[2]
        let order: ComparisonResult
        if let a = Double(left), let b = Double(right), a.isFinite, b.isFinite {
            order = a == b ? .orderedSame : a < b ? .orderedAscending : .orderedDescending
        } else {
            order = left.caseInsensitiveCompare(right)
        }
        let test: Bool
        switch arguments[1] {
        case "=": test = order == .orderedSame
        case "<>": test = order != .orderedSame
        case ">": test = order == .orderedDescending
        case "<": test = order == .orderedAscending
        case ">=": test = order != .orderedAscending
        case "<=": test = order != .orderedDescending
        default: return nil
        }
        if test { return arguments[3] }
        return arguments.count >= 5 && !arguments[4].hasPrefix("\\") ? arguments[4] : ""
    }

    static func numericPicture(_ value: String, picture: String) -> String? {
        guard let number = Double(value), number.isFinite, !picture.isEmpty, picture.count < 128 else { return nil }
        var sections = [""]
        var quoted = false
        for character in picture {
            if character == "'" { quoted.toggle() }
            if character == ";", !quoted { sections.append("") }
            else { sections[sections.count - 1].append(character) }
        }
        guard !quoted, sections.count <= 3 else { return nil }
        let index = number == 0 && sections.count == 3 ? 2 : number < 0 && sections.count > 1 ? 1 : 0
        let pattern = sections[index]
        if pattern.isEmpty { return "" }
        var digits = ""
        for character in pattern {
            if character == "'" { quoted.toggle() }
            else if !quoted { digits.append(character) }
        }
        if digits.isEmpty { return pattern.replacingOccurrences(of: "'", with: "") }
        guard digits.contains(where: { $0 == "0" || $0 == "#" }),
              digits.allSatisfy({ "0#.,%()+- $€£¥".contains($0) }), digits.filter({ $0 == "." }).count <= 1 else { return nil }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.positiveFormat = pattern
        return formatter.string(from: NSNumber(value: index == 1 ? abs(number) : number))
    }
}

final class TableFormulas {
    private let table: Table
    private let bookmarks: [String: String]
    private let columns: Int
    private lazy var starts = table.rows.map(TableEditing.gridStarts)
    private enum Value { case number(Double), text, invalid }
    private var cache: [UUID: Value] = [:]
    private var depth = 0
    private var exceeded = false
    private var prepared = false
    private var remaining = 2_000_000

    init(_ table: Table, bookmarks: [String: String]) {
        self.table = table
        self.bookmarks = bookmarks
        columns = table.columnCount
    }

    func reference(row: Int, cell: Int) -> FieldFormula.Reference {
        { [self] first, last, aggregate in
            prepare()
            return values(first.uppercased(), last?.uppercased(), row: row, cell: cell, aggregate: aggregate)
        }
    }

    // Resolves long chains a stretch at a time, so recursion stays shallow.
    private func prepare() {
        guard !prepared else { return }
        prepared = true
        let cells = table.rows.indices.flatMap { row in table.rows[row].cells.indices.map { (row, $0) } }
            .filter { formula(in: table.rows[$0.0].cells[$0.1]) != nil }
        var pending = cells
        while !pending.isEmpty {
            let count = pending.count
            for (row, cell) in pending.reversed() {
                exceeded = false
                _ = value(row: row, cell: cell)
            }
            exceeded = false
            pending = pending.reversed().filter { cache[table.rows[$0.0].cells[$0.1].id] == nil }
            guard pending.count < count else { break }
        }
        for (row, cell) in pending { cache[table.rows[row].cells[cell].id] = .invalid }
    }

    private func formula(in item: TableCell) -> String? {
        guard item.blocks.count == 1, case .paragraph(let paragraph) = item.blocks[0],
              let field = Fields.fields(in: paragraph.inlines).first, field.code.trimmed.hasPrefix("="),
              !Fields.isLocked(paragraph.inlines[field.begin]) else { return nil }
        return String(Fields.words(field.code).prefix { !$0.hasPrefix("\\") }.joined(separator: " ").dropFirst())
    }

    private func address(_ name: String) -> (Int, Int)? {
        let letters = name.prefix(while: { $0.isLetter })
        let suffix = name.dropFirst(letters.count)
        if letters == "R", let c = suffix.firstIndex(of: "C"),
           let row = Int(suffix[..<c]), let col = Int(suffix[suffix.index(after: c)...]),
           row > 0, row <= table.rows.count, col > 0, col <= columns { return (row - 1, col - 1) }
        guard !letters.isEmpty, letters.count <= 6, let row = Int(suffix), row > 0, row <= table.rows.count else { return nil }
        var col = 0
        for letter in letters.utf8 {
            guard (65...90).contains(letter) else { return nil }
            col = col * 26 + Int(letter - 64)
        }
        return col <= columns ? (row - 1, col - 1) : nil
    }

    private func values(_ name: String, _ end: String?, row: Int, cell: Int, aggregate: Bool) -> [Double]? {
        let column = starts[row][cell]
        var rows = table.rows.indices
        var cols = 0..<columns
        var positional = false
        let directional = ["ABOVE", "BELOW", "LEFT", "RIGHT"].contains(name)
        if let end {
            guard let (r, c) = address(name), let (s, d) = address(end) else { return nil }
            rows = min(r, s)..<(max(r, s) + 1)
            cols = min(c, d)..<(max(c, d) + 1)
            positional = true
        } else if aggregate && (directional || name == "R" || name == "C") {
            switch name {
            case "ABOVE", "BELOW", "C":
                cols = column..<(column + 1)
                if name == "ABOVE" { rows = 0..<row }
                if name == "BELOW" { rows = (row + 1)..<table.rows.count }
            default:
                rows = row..<(row + 1)
                if name == "LEFT" { cols = 0..<column }
                if name == "RIGHT" { cols = (column + 1)..<columns }
            }
        } else if let (r, c) = address(name) {
            rows = r..<(r + 1)
            cols = c..<(c + 1)
            positional = true
        } else { return nil }

        var numbers: [Double] = []
        for r in rows {
            let source = table.rows[r]
            if (name == "ABOVE" || name == "BELOW") && source.isHeader { continue }
            for i in source.cells.indices {
                guard remaining > 0 else { return nil }
                remaining -= 1
                // Word addresses count the cells in a row; directions follow the grid.
                let left = positional ? i : starts[r][i]
                let span = positional ? 1 : max(1, source.cells[i].gridSpan)
                if left >= cols.upperBound { break }
                if left + span <= cols.lowerBound || (row == r && cell == i) { continue }
                if source.cells[i].verticalMerge == .continue { continue }
                switch value(row: r, cell: i) {
                case .number(let number): numbers.append(number)
                case .text: continue
                case .invalid: return nil
                }
            }
        }
        return numbers
    }

    private func value(row: Int, cell: Int) -> Value {
        let item = table.rows[row].cells[cell]
        if let cached = cache[item.id] { return cached }
        guard !exceeded else { return .invalid }
        guard depth < 24 else {
            exceeded = true
            return .invalid
        }
        depth += 1
        defer { depth -= 1 }
        // Mark active cells invalid so a cycle keeps its original Word results.
        cache[item.id] = .invalid
        if let body = formula(in: item) {
            guard let result = FieldFormula.evaluate(body, bookmarks: bookmarks, reference: reference(row: row, cell: cell)),
                  let number = Double(result) else {
                if exceeded { cache[item.id] = nil }
                return .invalid
            }
            cache[item.id] = .number(number)
            return .number(number)
        }
        let result = Self.number(in: item.plainText)
        cache[item.id] = result
        return result
    }

    private static let codes: Set<String> = [
        "USD", "EUR", "GBP", "JPY", "CNY", "KRW", "TWD", "HKD", "SGD", "AUD", "CAD", "NZD", "CHF", "SEK", "NOK", "DKK", "INR",
    ]
    private static let units: Set<String> = [
        "円", "元", "원", "個", "人", "名", "本", "枚", "件", "台", "冊", "回", "点", "日", "時間", "分", "秒",
        "mg", "g", "kg", "t", "oz", "lb", "lbs", "mm", "cm", "m", "km", "in", "ft", "yd", "mi", "ml", "l",
        "s", "sec", "min", "h", "hr", "hrs", "hour", "hours", "day", "days", "pc", "pcs", "ea",
    ]

    private static func number(in source: String) -> Value {
        var scalars = String.UnicodeScalarView()
        for scalar in source.unicodeScalars {
            switch scalar.value {
            case 0xFF01...0xFF5E: scalars.append(UnicodeScalar(scalar.value - 0xFEE0) ?? scalar)
            case 0x2212: scalars.append("-")
            case 0x00A0, 0x2009, 0x202F, 0x3000: scalars.append(" ")
            default: scalars.append(scalar)
            }
        }
        var text = String(scalars).trimmed
        guard text.unicodeScalars.contains(where: { $0.properties.generalCategory == .decimalNumber }) else { return .text }
        let parenthesized = text.hasPrefix("(") && text.hasSuffix(")")
        if parenthesized { text = String(text.dropFirst().dropLast()).trimmed }
        // Digits that can't be read safely keep Word's result instead of dropping out of a total.
        guard let match = text.wholeMatch(of: #/([+\-]?)\s*([A-Za-z]{0,3}\p{Sc}|[A-Z]{3})?\s*([+\-]?)\s*([0-9]{1,3}(?:,[0-9]{3})+(?:\.[0-9]+)?|[0-9]+(?:\.[0-9]*)?|\.[0-9]+)\s*([^0-9\s]*)/#),
              match.1.isEmpty || match.3.isEmpty, !parenthesized || (match.1.isEmpty && match.3.isEmpty),
              let number = Double(match.4.replacingOccurrences(of: ",", with: "")), number.isFinite else { return .invalid }
        if let prefix = match.2, prefix.allSatisfy(\.isLetter), !codes.contains(String(prefix)) { return .invalid }
        let suffix = String(match.5)
        let symbol = suffix.unicodeScalars.count == 1 && suffix.unicodeScalars.first?.properties.generalCategory == .currencySymbol
        guard suffix.isEmpty || suffix == "%" || symbol || codes.contains(suffix) || units.contains(suffix.lowercased()) else { return .invalid }
        let negative = parenthesized || match.1 == "-" || match.3 == "-"
        return .number((negative ? -number : number) / (suffix == "%" ? 100 : 1))
    }
}
