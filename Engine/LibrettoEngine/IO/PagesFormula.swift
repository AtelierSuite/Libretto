import Foundation

extension PagesNumbers {
    struct Formula: Sendable {
        enum Token: Sendable {
            case reference(Position)
            case range([Position])
            case literal(Decimal)
            case operation(UInt64)
            case function(UInt64, Int)
        }

        private var tokens: [Token] = []

        init?(_ nodes: [ProtoMessage], at origin: Position, budget: inout Int) {
            guard !nodes.isEmpty, nodes.count <= 1024 else { return nil }
            for node in nodes {
                let kind = node.uint(1)
                switch kind {
                case 1...5, 13...15:
                    tokens.append(.operation(kind))
                case 16:
                    let function = node.uint(2)
                    guard [1, 15, 30, 84, 86, 88, 113, 126, 168].contains(function),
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

        func value(_ lookup: (Position) -> Decimal?) -> Decimal? {
            var stack: [[Decimal]] = []
            for token in tokens {
                switch token {
                case .literal(let value): stack.append([value])
                case .reference(let position):
                    guard let value = lookup(position) else { return nil }
                    stack.append([value])
                case .range(let cells):
                    var values: [Decimal] = []
                    for position in cells {
                        guard let value = lookup(position) else { return nil }
                        values.append(value)
                    }
                    stack.append(values)
                case .operation(let kind):
                    guard let right = stack.popLast(), right.count == 1 else { return nil }
                    if kind >= 13 {
                        switch kind {
                        case 13: stack.append([-right[0]])
                        case 14: stack.append(right)
                        default:
                            guard let result = Self.binary(4, right[0], 100) else { return nil }
                            stack.append([result])
                        }
                    } else {
                        guard let left = stack.popLast(), left.count == 1,
                              let result = Self.binary(kind, left[0], right[0]) else { return nil }
                        stack.append([result])
                    }
                case .function(let kind, let count):
                    guard count <= stack.count, let result = Self.function(kind, stack.suffix(count).flatMap({ $0 })) else { return nil }
                    stack.removeLast(count)
                    stack.append([result])
                }
            }
            guard stack.count == 1, stack[0].count == 1 else { return nil }
            return stack[0][0]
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

        private static func function(_ kind: UInt64, _ values: [Decimal]) -> Decimal? {
            guard let first = values.first else { return nil }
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
            case 126:
                guard values.count == 2, let digits = Int(values[1].description), (-34...34).contains(digits) else { return nil }
                var input = first, result = Decimal.zero
                NSDecimalRound(&result, &input, digits, .plain)
                return result.isNaN ? nil : result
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
