import Foundation

struct FieldFormula {
    private var input: Substring
    private let bookmarks: [String: String]

    private init(_ expression: String, bookmarks: [String: String]) {
        input = expression[...]
        self.bookmarks = bookmarks
    }

    static func evaluate(_ expression: String, bookmarks: [String: String]) -> String? {
        guard expression.utf8.count <= 4096 else { return nil }
        var parser = FieldFormula(expression, bookmarks: bookmarks)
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
                var values: [Double] = []
                repeat {
                    guard let argument = expression(depth: depth + 1) else { return nil }
                    values.append(argument)
                } while take(",")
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
                case "PRODUCT": value = values.reduce(1, *)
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
                guard let raw = bookmarks[name], let number = Double(raw) else { return nil }
                value = number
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
