import Foundation

extension PagesNumbers {
    struct Formula: Sendable {
        enum Token: Sendable {
            case reference(Position)
            case range([Position])
            case literal(Decimal)
            case string(String)
            case boolean(Bool)
            case branch([Token])
            case operation(UInt64)
            case function(UInt64, Int)
        }

        private let tokens: [Token]
        let nodeCount: Int

        init?(_ nodes: [ProtoMessage], at origin: Position, budget: inout Int) {
            var remaining = 1024
            guard let parsed = Self.parse(nodes, at: origin, budget: &budget, remaining: &remaining, depth: 0) else { return nil }
            tokens = parsed
            nodeCount = 1024 - remaining
        }

        private static func parse(_ nodes: [ProtoMessage], at origin: Position, budget: inout Int,
                                  remaining: inout Int, depth: Int) -> [Token]? {
            guard !nodes.isEmpty, nodes.count <= remaining, depth <= 12 else { return nil }
            remaining -= nodes.count
            var tokens: [Token] = []
            var branches: [[Token]] = []
            for node in nodes {
                let kind = node.uint(1)
                switch kind {
                case 1...15:
                    tokens.append(.operation(kind))
                case 16:
                    let function = node.uint(2)
                    guard Aggregate(rawValue: function) != nil || Lookup(rawValue: function) != nil ||
                            [1, 7, 15, 30, 62, 65, 74, 84, 86, 88, 92, 96, 102, 113, 126, 127, 128, 133, 138, 147, 157, 168].contains(function),
                          let count = Int(exactly: node.uint(3)), count > 0, count <= tokens.count else { return nil }
                    tokens.append(.function(function, count))
                case 17:
                    if let high = node.optionalUInt(43), let low = node.optionalUInt(42) {
                        let bits = UInt128(high) << 64 | UInt128(low)
                        let bytes = (0..<16).map { UInt8(truncatingIfNeeded: bits >> (8 * $0)) }
                        guard let value = PagesNumbers.decode(bytes[...]) else { return nil }
                        tokens.append(.literal(value))
                    } else {
                        guard !node.has(42), !node.has(43), let number = node.float(4), number.isFinite,
                              let value = Decimal(string: String(number), locale: Locale(identifier: "en_US_POSIX")) else { return nil }
                        tokens.append(.literal(value))
                    }
                case 18:
                    guard let flag = node.bool(5) else { return nil }
                    tokens.append(.boolean(flag))
                case 19:
                    guard let text = node.string(6), text.utf8.count <= 1024 else { return nil }
                    tokens.append(.string(text))
                case 26:
                    guard let nested = node.message(14),
                          let body = parse(nested.messages(1), at: origin, budget: &budget, remaining: &remaining,
                                           depth: depth + branches.count + 1) else { return nil }
                    tokens.append(.branch(body))
                case 34:
                    guard depth + branches.count < 12 else { return nil }
                    branches.append(tokens)
                    tokens = []
                case 35:
                    guard !tokens.isEmpty, var parent = branches.popLast() else { return nil }
                    parent.append(.branch(tokens))
                    tokens = parent
                case 36:
                    guard budget > 0, !node.has(28), !node.has(16),
                          let column = Self.coordinate(node.message(26), origin.column),
                          let row = Self.coordinate(node.message(27), origin.row) else { return nil }
                    budget -= 1
                    tokens.append(.reference(Position(row: row, column: column)))
                case 29:
                    guard case .reference(let end) = tokens.popLast(), case .reference(let start) = tokens.popLast(),
                          let range = Self.rectangle(start, end, budget: &budget) else { return nil }
                    tokens.append(.range(range))
                case 67:
                    guard !node.has(28), !node.has(16), let range = node.message(40), range.bool(5) != false,
                          let columns = Self.bounds(range, 1, origin.column), let rows = Self.bounds(range, 2, origin.row),
                          let cells = Self.rectangle(Position(row: rows.0, column: columns.0),
                                                     Position(row: rows.1, column: columns.1), budget: &budget) else { return nil }
                    tokens.append(.range(cells))
                default: return nil
                }
            }
            return branches.isEmpty ? tokens : nil
        }

        private static func coordinate(_ ref: ProtoMessage?, _ base: Int) -> Int? {
            guard let ref, let raw = ref.optionalUInt(1), raw <= 200_000 else { return nil }
            let distance = Int(raw >> 1)
            let value = raw & 1 == 0 ? distance : -distance - 1
            return ref.uint(2) == 0 ? base + value : value
        }

        private static func bounds(_ range: ProtoMessage, _ field: Int, _ base: Int) -> (Int, Int)? {
            let relative = range.messages(field), absolute = range.messages(field + 2)
            guard relative.count + absolute.count == 1, let span = relative.first ?? absolute.first,
                  let first = span.optionalUInt(1) else { return nil }
            let start = Int64(bitPattern: first), end = Int64(bitPattern: span.optionalUInt(2) ?? first)
            guard (-100_000...100_000).contains(start), (-100_000...100_000).contains(end) else { return nil }
            let offset = relative.isEmpty ? 0 : base
            return (offset + Int(start), offset + Int(end))
        }

        private static func rectangle(_ start: Position, _ end: Position, budget: inout Int) -> [Position]? {
            guard start.row >= 0, start.column >= 0, start.row <= end.row, start.column <= end.column,
                  end.row - start.row < 4096, end.column - start.column < 4096 else { return nil }
            let size = (end.row - start.row + 1) * (end.column - start.column + 1)
            guard size <= min(budget, 4096) else { return nil }
            budget -= size
            return (start.row...end.row).flatMap { row in
                (start.column...end.column).map { Position(row: row, column: $0) }
            }
        }

        private enum Scalar {
            case number(Decimal)
            case string(String)

            var number: Decimal? {
                if case .number(let n) = self { return n }
                return nil
            }

            var text: String {
                switch self {
                case .number(let n): return n.description
                case .string(let s): return s
                }
            }
        }

        private enum Operand {
            case blank
            case scalar(Scalar)
            case grid([Scalar], Int)
            case boolean(Bool)
            case branch([Token])

            var number: Decimal? {
                if case .blank = self { return 0 }
                guard case .scalar(let item) = self else { return nil }
                return item.number
            }

            var grid: (values: [Scalar], width: Int)? {
                switch self {
                case .scalar(let item): return ([item], 1)
                case .grid(let items, let width): return (items, width)
                default: return nil
                }
            }
        }

        func value(text: [Position: String] = [:], blanks: [Position: PagesNumberFormat] = [:],
                   _ lookup: (Position) -> Decimal?) -> Decimal? {
            func item(_ position: Position) -> Scalar? {
                if let string = text[position] { return .string(string) }
                return lookup(position).map(Scalar.number)
            }
            var stack: [Operand] = []
            var pending: [(ArraySlice<Token>, Int)] = []
            var code = tokens[...]
            var base = 0
            while true {
                guard let token = code.popFirst() else {
                    guard stack.count == base + 1 else { return nil }
                    guard let parent = pending.popLast() else { return stack[0].number }
                    (code, base) = parent
                    continue
                }
                switch token {
                case .literal(let value): stack.append(.scalar(.number(value)))
                case .string(let value): stack.append(.scalar(.string(value)))
                case .boolean(let value): stack.append(.boolean(value))
                case .branch(let body): stack.append(.branch(body))
                case .reference(let position):
                    if blanks[position] != nil, text[position] == "" {
                        stack.append(.blank)
                        continue
                    }
                    guard let value = item(position) else { return nil }
                    stack.append(.scalar(value))
                case .range(let cells):
                    guard let start = cells.first, let end = cells.last else { return nil }
                    var values: [Scalar] = []
                    for position in cells {
                        guard let value = item(position) else { return nil }
                        values.append(value)
                    }
                    stack.append(.grid(values, end.column - start.column + 1))
                case .operation(6):
                    guard stack.count >= base + 2, case .scalar(let b) = stack.popLast(), case .scalar(let a) = stack.popLast(),
                          a.text.utf8.count + b.text.utf8.count <= 1024 else { return nil }
                    stack.append(.scalar(.string(a.text + b.text)))
                case .operation(let kind) where kind == 11 || kind == 12:
                    guard stack.count >= base + 2, let right = stack.popLast(), let left = stack.popLast() else { return nil }
                    let equal: Bool
                    switch (left, right) {
                    case (.scalar(.number(let a)), .scalar(.number(let b))): equal = a == b
                    case (.scalar(.string(let a)), .scalar(.string(let b))): equal = a.lowercased() == b.lowercased()
                    case (.boolean(let a), .boolean(let b)): equal = a == b
                    default: return nil
                    }
                    stack.append(.boolean(equal == (kind == 11)))
                case .operation(let kind):
                    guard stack.count > base, let right = stack.popLast()?.number else { return nil }
                    if kind >= 13 {
                        switch kind {
                        case 13: stack.append(.scalar(.number(-right)))
                        case 14: stack.append(.scalar(.number(right)))
                        default:
                            guard let result = Self.binary(4, right, 100) else { return nil }
                            stack.append(.scalar(.number(result)))
                        }
                    } else {
                        guard stack.count > base, let left = stack.popLast()?.number else { return nil }
                        switch kind {
                        case 7: stack.append(.boolean(left > right))
                        case 8: stack.append(.boolean(left >= right))
                        case 9: stack.append(.boolean(left < right))
                        case 10: stack.append(.boolean(left <= right))
                        default:
                            guard let result = Self.binary(kind, left, right) else { return nil }
                            stack.append(.scalar(.number(result)))
                        }
                    }
                case .function(let kind, let count):
                    guard count <= stack.count - base else { return nil }
                    let arguments = stack.suffix(count)
                    let result: Operand
                    if let lookup = Lookup(rawValue: kind) {
                        guard let output = Self.lookupValue(lookup, Array(arguments)) else { return nil }
                        stack.removeLast(count)
                        stack.append(output)
                        continue
                    }
                    if let aggregate = Aggregate(rawValue: kind) {
                        guard let total = Self.aggregate(aggregate, Array(arguments)) else { return nil }
                        stack.removeLast(count)
                        stack.append(.scalar(.number(total)))
                        continue
                    }
                    switch kind {
                    case 62:
                        guard count == 3, case .boolean(let condition) = arguments.first else { return nil }
                        let selected = arguments[arguments.startIndex + (condition ? 1 : 2)]
                        if case .branch(let body) = selected {
                            pending.append((code, base))
                            stack.removeLast(count)
                            base = stack.count
                            code = body[...]
                            continue
                        } else {
                            result = selected
                        }
                    case 7, 96, 102:
                        var flags: [Bool] = []
                        for argument in arguments {
                            guard case .boolean(let flag) = argument else { return nil }
                            flags.append(flag)
                        }
                        if kind == 96 && count != 1 { return nil }
                        result = .boolean(kind == 102 ? flags.contains(true) : kind == 96 ? !flags[0] : !flags.contains(false))
                    default:
                        var values: [Decimal] = []
                        for argument in arguments {
                            switch argument {
                            case .blank where [15, 30, 84, 86, 88, 113, 147, 168].contains(kind): continue
                            case .scalar(.number(let number)): values.append(number)
                            case .grid(let items, _): values += items.compactMap(\.number)
                            default: return nil
                            }
                        }
                        guard let output = Self.function(kind, values, count: count) else { return nil }
                        result = .scalar(.number(output))
                    }
                    stack.removeLast(count)
                    stack.append(result)
                }
            }
        }

        private static func binary(_ kind: UInt64, _ left: Decimal, _ right: Decimal) -> Decimal? {
            var a = left, b = right, result = Decimal.zero
            let status: Decimal.CalculationError
            switch kind {
            case 1: status = NSDecimalAdd(&result, &a, &b, .plain)
            case 2: status = NSDecimalSubtract(&result, &a, &b, .plain)
            case 3: status = NSDecimalMultiply(&result, &a, &b, .plain)
            case 4:
                guard b != 0 else { return nil }
                status = NSDecimalDivide(&result, &a, &b, .plain)
            case 5:
                guard let power = Int(b.description), (0...32).contains(power), a != 0 || power != 0 else { return nil }
                status = NSDecimalPower(&result, &a, power, .plain)
            default: return nil
            }
            return status == .noError && !result.isNaN ? result : nil
        }

        private static func rounded(_ value: Decimal, digits: Int, mode: Decimal.RoundingMode) -> Decimal? {
            guard (-34...34).contains(digits) else { return nil }
            var input = value, result = Decimal.zero
            NSDecimalRound(&result, &input, digits, mode)
            return result.isNaN ? nil : result
        }

        private static func function(_ kind: UInt64, _ values: [Decimal], count: Int) -> Decimal? {
            guard let first = values.first else { return kind == 30 || kind == 168 ? 0 : nil }
            switch kind {
            case 1: return values.count == 1 ? abs(first) : nil
            case 30: return Decimal(values.count)
            case 84: return values.max()
            case 88: return values.min()
            case 86:
                let sorted = values.sorted(), mid = sorted.count / 2
                if sorted.count % 2 == 1 { return sorted[mid] }
                guard let pair = binary(1, sorted[mid - 1], sorted[mid]) else { return nil }
                return binary(4, pair, 2)
            case 65: return values.count == 1 ? rounded(first, digits: 0, mode: .down) : nil
            case 74, 138:
                guard count == 2, values.count >= 2, let last = values.last, let rank = Int(last.description),
                      rank > 0, rank < values.count else { return nil }
                let sorted = values.dropLast().sorted()
                return sorted[kind == 74 ? sorted.count - rank : rank - 1]
            case 92:
                guard count == 2, values.count == 2, let quotient = binary(4, first, values[1]),
                      let whole = rounded(quotient, digits: 0, mode: .down),
                      let product = binary(3, whole, values[1]) else { return nil }
                return binary(2, first, product)
            case 126, 127, 128, 157:
                guard values.count == count else { return nil }
                let digits: Int
                if count == 1 && kind == 157 { digits = 0 }
                else if count == 2, let places = Int(values[1].description) { digits = places }
                else { return nil }
                if kind == 126 { return rounded(first, digits: digits, mode: .plain) }
                let awayFromZero = kind == 128
                return rounded(first, digits: digits, mode: awayFromZero == (first >= 0) ? .up : .down)
            case 133: return values.count == 1 ? (first == 0 ? 0 : first < 0 ? -1 : 1) : nil
            case 147:
                var sum = Decimal.zero
                for value in values {
                    guard let square = binary(3, value, value), let next = binary(1, sum, square) else { return nil }
                    sum = next
                }
                return sum
            case 15, 113, 168:
                var total = first
                for item in values.dropFirst() {
                    guard let next = binary(kind == 113 ? 3 : 1, total, item) else { return nil }
                    total = next
                }
                return kind == 15 ? binary(4, total, Decimal(values.count)) : total
            default: return nil
            }
        }
    }
}

extension PagesNumbers.Formula {
    static func relocated(_ nodes: [ProtoMessage], from old: PagesNumbers.Position, to new: PagesNumbers.Position,
                          rows: [Int: Int], columns: [Int: Int], depth: Int = 0) -> [ProtoMessage]? {
        guard depth <= 12 else { return nil }
        var result = nodes
        func span(_ first: Int, _ last: Int, _ map: [Int: Int]) -> (Int, Int)? {
            guard first >= 0, first <= last, last - first < 4096 else { return nil }
            let kept = (first...last).compactMap { map[$0] }
            guard let a = kept.first, let b = kept.last else { return nil }
            return (a, b)
        }
        for index in nodes.indices {
            switch nodes[index].uint(1) {
            case 26:
                guard var branch = nodes[index].message(14),
                      let moved = relocated(branch.messages(1), from: old, to: new, rows: rows, columns: columns, depth: depth + 1)
                else { return nil }
                branch.replace(1, withMessages: moved)
                result[index].set(14, message: branch)
            case 36:
                let end = index + 2 < nodes.count && nodes[index + 2].uint(1) == 29 ? index + 1 : index
                if index + 1 < nodes.count && nodes[index + 1].uint(1) == 29 { continue }
                guard end == index || nodes[end].uint(1) == 36 else { return nil }
                for (field, before, after, map) in [(26, old.column, new.column, columns), (27, old.row, new.row, rows)] {
                    guard let first = coordinate(nodes[index].message(field), before),
                          let last = coordinate(nodes[end].message(field), before),
                          let moved = span(first, last, map) else { return nil }
                    for i in index...end {
                        guard var reference = nodes[i].message(field) else { return nil }
                        let value = (i == index ? moved.0 : moved.1) - (reference.uint(2) == 0 ? after : 0)
                        reference.set(1, .varint(UInt64(value < 0 ? -2 * value - 1 : 2 * value)))
                        result[i].set(field, message: reference)
                    }
                }
            case 67:
                guard var range = nodes[index].message(40) else { return nil }
                for (field, before, after, map) in [(1, old.column, new.column, columns), (2, old.row, new.row, rows)] {
                    let key = range.has(field) ? field : field + 2
                    guard var pair = range.message(key), let (first, last) = bounds(range, field, before),
                          let moved = span(first, last, map) else { return nil }
                    let base = key == field ? after : 0
                    pair.set(1, .varint(UInt64(bitPattern: Int64(moved.0 - base))))
                    if pair.has(2) || moved.0 != moved.1 {
                        pair.set(2, .varint(UInt64(bitPattern: Int64(moved.1 - base))))
                    }
                    range.set(key, message: pair)
                }
                result[index].set(40, message: range)
            default: break
            }
        }
        return result
    }
}

extension PagesNumbers.Formula {
    private enum Lookup: UInt64 {
        case choose = 19, columns = 23, horizontal = 59, index = 63, lookup = 81, match = 83
        case rows = 130, vertical = 165, xlookup = 314, xmatch = 315
    }

    private static func lookupValue(_ kind: Lookup, _ args: [Operand]) -> Operand? {
        func integer(_ index: Int) -> Int? {
            guard args.indices.contains(index), let n = args[index].number else { return nil }
            return Int(n.description)
        }
        func vector(_ index: Int) -> [Scalar]? {
            guard args.indices.contains(index), let grid = args[index].grid,
                  grid.width == 1 || grid.width == grid.values.count else { return nil }
            return grid.values
        }
        func number(_ value: Int) -> Operand { .scalar(.number(Decimal(value))) }
        switch kind {
        case .choose:
            guard let index = integer(0), index > 0, index < args.count else { return nil }
            return args[index]
        case .index, .columns, .rows:
            guard let grid = args[0].grid else { return nil }
            let height = grid.values.count / grid.width
            if kind != .index { return args.count == 1 ? number(kind == .rows ? height : grid.width) : nil }
            guard (2...3).contains(args.count), let row = integer(1), (1...height).contains(row),
                  let column = args.count == 2 ? 1 : integer(2), (1...grid.width).contains(column) else { return nil }
            return .scalar(grid.values[(row - 1) * grid.width + column - 1])
        default: break
        }

        guard case .scalar(let key) = args[0], args.count >= 2, let grid = args[1].grid else { return nil }
        let keys: [Scalar]
        var results: [Scalar]?
        var mode = 0, direction = 1
        var fallback: Operand?
        switch kind {
        case .horizontal, .vertical:
            let vertical = kind == .vertical
            let height = grid.values.count / grid.width
            guard (3...4).contains(args.count), let index = integer(2),
                  index > 0, index <= (vertical ? grid.width : height) else { return nil }
            func slice(_ offset: Int) -> [Scalar] {
                if vertical { return (0..<height).map { grid.values[$0 * grid.width + offset] } }
                let start = offset * grid.width
                return Array(grid.values[start..<(start + grid.width)])
            }
            keys = slice(0)
            results = slice(index - 1)
            if args.count == 3 { mode = -1 }
            else if case .boolean(let approximate) = args[3] { mode = approximate ? -1 : 2 }
            else if let flag = integer(3), flag == 0 || flag == 1 { mode = flag == 0 ? 2 : -1 }
            else { return nil }
        case .match, .lookup, .xmatch, .xlookup:
            guard let search = vector(1) else { return nil }
            keys = search
            if kind == .match {
                guard args.count <= 3, let flag = args.count == 2 ? 1 : integer(2), (-1...1).contains(flag) else { return nil }
                mode = flag == 0 ? 2 : -flag
            } else if kind == .lookup {
                guard args.count <= 3, let output = vector(args.count == 3 ? 2 : 1) else { return nil }
                results = output
                mode = -1
            } else {
                let offset = kind == .xmatch ? 2 : 4
                if kind == .xlookup {
                    guard let output = vector(2) else { return nil }
                    results = output
                    if args.count >= 4 { fallback = args[3] }
                }
                guard args.count <= offset + 2, let match = args.count > offset ? integer(offset) : 0,
                      (-1...2).contains(match), let order = args.count > offset + 1 ? integer(offset + 1) : 1,
                      order == 1 || order == -1 else { return nil }
                mode = match
                direction = order
            }
        default: return nil
        }
        if let results, results.count != keys.count { return nil }
        if case .string(let text) = key {
            guard mode >= 0, text.utf8.count <= 1024, mode != 2 || text.last != "~" else { return nil }
        }
        var best: Int?
        var nearest: Decimal?
        for step in keys.indices {
            let i = direction == 1 ? step : keys.count - step - 1
            switch (key, keys[i]) {
            case (.number(let target), .number(let value)):
                if value == target { best = i; break }
                if (mode == -1 && value < target && (nearest.map { value > $0 } ?? true)) ||
                    (mode == 1 && value > target && (nearest.map { value < $0 } ?? true)) {
                    nearest = value
                    best = i
                }
                continue
            case (.string(let pattern), .string(let value)):
                let matches = mode == 2 ? Criterion.match(value.lowercased(), pattern: pattern.lowercased())
                    : value.lowercased() == pattern.lowercased()
                if !matches { continue }
                best = i
            default: continue
            }
            break
        }
        guard let best else { return fallback }
        if let results { return .scalar(results[best]) }
        return number(best + 1)
    }

    private enum Aggregate: UInt64 {
        case countIf = 33, sumIf = 145, sumProduct = 146, sumIfs = 231, averageIfs = 232
        case countIfs = 233, averageIf = 234, maxIfs = 309, minIfs = 310
    }

    private struct Criterion {
        let comparison: String
        let target: Scalar

        init?(_ scalar: Scalar) {
            guard case .string(let pattern) = scalar else {
                comparison = "="
                target = scalar
                return
            }
            guard pattern.utf8.count <= 1024 else { return nil }
            let prefix = ["<=", ">=", "<>", "=", "<", ">"].first(where: pattern.hasPrefix) ?? ""
            comparison = prefix.isEmpty ? "=" : prefix
            let text = String(pattern.dropFirst(prefix.count))
            if let real = Double(text), real.isFinite, text.utf8.count <= 40,
               let number = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")), !number.isNaN {
                target = .number(number)
            } else {
                guard comparison == "=" || comparison == "<>", text.last != "~" else { return nil }
                target = .string(text.lowercased())
            }
        }

        static func match(_ text: String, pattern: String) -> Bool {
            guard pattern.contains(where: { "*?~".contains($0) }) else { return text == pattern }
            var i = text.startIndex, p = pattern.startIndex
            var star: String.Index?
            var retry = i
            while i != text.endIndex {
                if p != pattern.endIndex {
                    let symbol = pattern[p]
                    if symbol == "*" {
                        pattern.formIndex(after: &p)
                        star = p
                        retry = i
                        continue
                    }
                    if symbol == "~" { pattern.formIndex(after: &p) }
                    if symbol == "?" || pattern[p] == text[i] {
                        text.formIndex(after: &i)
                        pattern.formIndex(after: &p)
                        continue
                    }
                }
                guard let star, retry != text.endIndex else { return false }
                text.formIndex(after: &retry)
                i = retry
                p = star
            }
            return pattern[p...].allSatisfy { $0 == "*" }
        }

        func matches(_ item: Scalar) -> Bool {
            switch (item, target) {
            case (.number(let a), .number(let b)):
                switch comparison {
                case ">": return a > b
                case ">=": return a >= b
                case "<": return a < b
                case "<=": return a <= b
                case "<>": return a != b
                default: return a == b
                }
            case (.string(let a), .string(let b)):
                return Self.match(a.lowercased(), pattern: b) == (comparison == "=")
            default: return comparison == "<>"
            }
        }
    }

    private static func aggregate(_ kind: Aggregate, _ arguments: [Operand]) -> Decimal? {
        guard let first = arguments.first?.grid else { return nil }
        func aligned(_ index: Int) -> [Scalar]? {
            guard let grid = arguments[index].grid, grid.width == first.width,
                  grid.values.count == first.values.count else { return nil }
            return grid.values
        }
        if kind == .sumProduct {
            var products = Array(repeating: Decimal(1), count: first.values.count)
            for index in arguments.indices {
                guard let items = aligned(index) else { return nil }
                for i in items.indices {
                    guard let product = binary(3, products[i], items[i].number ?? 0) else { return nil }
                    products[i] = product
                }
            }
            return function(168, products, count: 1)
        }
        let count = arguments.count
        let filters: Range<Int>
        let values: [Scalar]
        switch kind {
        case .sumIf, .averageIf, .countIf:
            guard count == 2 || (count == 3 && kind != .countIf), let output = aligned(count == 3 ? 2 : 0) else { return nil }
            filters = 0..<2
            values = output
        default:
            filters = (kind == .countIfs ? 0 : 1)..<count
            guard !filters.isEmpty, filters.count.isMultiple(of: 2) else { return nil }
            values = first.values
        }
        var selected = Array(values.indices)
        for index in stride(from: filters.lowerBound, to: filters.upperBound, by: 2) {
            guard let tested = aligned(index), case .scalar(let value) = arguments[index + 1],
                  let criterion = Criterion(value) else { return nil }
            selected.removeAll { !criterion.matches(tested[$0]) }
        }
        if kind == .countIf || kind == .countIfs { return Decimal(selected.count) }
        let numbers = selected.compactMap { values[$0].number }
        switch kind {
        case .averageIf, .averageIfs: return function(15, numbers, count: 1)
        case .minIfs: return numbers.min() ?? 0
        case .maxIfs: return numbers.max() ?? 0
        default: return function(168, numbers, count: 1)
        }
    }
}
