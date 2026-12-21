import Foundation

extension PagesNumbers {
    struct Formula: Sendable {
        enum Token: Sendable {
            case reference(Position)
            case range([Position])
            case literal(Decimal)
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
                case 1...5, 7...15:
                    tokens.append(.operation(kind))
                case 16:
                    let function = node.uint(2)
                    guard [1, 7, 15, 30, 62, 65, 74, 84, 86, 88, 92, 96, 102, 113, 126, 127, 128, 133, 138, 147, 157, 168].contains(function),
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

        private enum Operand {
            case numbers([Decimal])
            case boolean(Bool)
            case branch([Token])

            var number: Decimal? {
                guard case .numbers(let values) = self, values.count == 1 else { return nil }
                return values[0]
            }
        }

        func value(skipping nonnumeric: Set<Position> = [], _ lookup: (Position) -> Decimal?) -> Decimal? {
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
                case .literal(let value): stack.append(.numbers([value]))
                case .boolean(let value): stack.append(.boolean(value))
                case .branch(let body): stack.append(.branch(body))
                case .reference(let position):
                    guard let value = lookup(position) else { return nil }
                    stack.append(.numbers([value]))
                case .range(let cells):
                    var values: [Decimal] = []
                    for position in cells where !nonnumeric.contains(position) {
                        guard let value = lookup(position) else { return nil }
                        values.append(value)
                    }
                    stack.append(.numbers(values))
                case .operation(let kind):
                    guard stack.count > base, let right = stack.popLast()?.number else { return nil }
                    if kind >= 13 {
                        switch kind {
                        case 13: stack.append(.numbers([-right]))
                        case 14: stack.append(.numbers([right]))
                        default:
                            guard let result = Self.binary(4, right, 100) else { return nil }
                            stack.append(.numbers([result]))
                        }
                    } else {
                        guard stack.count > base, let left = stack.popLast()?.number else { return nil }
                        switch kind {
                        case 7: stack.append(.boolean(left > right))
                        case 8: stack.append(.boolean(left >= right))
                        case 9: stack.append(.boolean(left < right))
                        case 10: stack.append(.boolean(left <= right))
                        case 11: stack.append(.boolean(left == right))
                        case 12: stack.append(.boolean(left != right))
                        default:
                            guard let result = Self.binary(kind, left, right) else { return nil }
                            stack.append(.numbers([result]))
                        }
                    }
                case .function(let kind, let count):
                    guard count <= stack.count - base else { return nil }
                    let arguments = stack.suffix(count)
                    let result: Operand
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
                            guard case .numbers(let numbers) = argument else { return nil }
                            values += numbers
                        }
                        guard let output = Self.function(kind, values, count: count) else { return nil }
                        result = .numbers([output])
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
