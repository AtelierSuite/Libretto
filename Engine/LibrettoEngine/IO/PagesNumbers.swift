import Foundation

struct PagesNumbers: Sendable {
    struct Position: Hashable, Sendable {
        var row: Int
        var column: Int
    }

    struct Cell: Sendable {
        var tile: UInt64
        var row: Int
        var offset: Int
        var value: Decimal
        var format: PagesNumberFormat?
        var inputs: [Position]?
    }

    var locale: Locale
    var cells: [Position: Cell] = [:]
    var positions: [UUID: Position] = [:]
    var supported = true
    var remainingReferences = 250_000

    mutating func record(_ id: UUID, at position: Position, tile: UInt64, row: Int, offset: Int,
                         bytes: ArraySlice<UInt8>, format: PagesNumberFormat?, formulas: [UInt64: ProtoMessage]) {
        guard supported else { return }
        guard bytes.count >= 28, bytes.first == 5 else { supported = false; return }
        let flags = bytes.dropFirst(8).prefix(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard flags & 1 == 1, flags & ~0x7261 == 0,
              let value = Self.decode(bytes.dropFirst(12).prefix(16)) else { supported = false; return }
        var inputs: [Position]?
        if flags & 0x200 != 0 {
            let keyBytes = bytes.dropFirst(28 + (flags & 0x60).nonzeroBitCount * 4).prefix(4)
            let key = keyBytes.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            guard keyBytes.count == 4, let formula = formulas[key]?.message(5)?.message(1),
                  let references = Self.inputs(formula.messages(1), at: position) else { supported = false; return }
            guard references.count <= remainingReferences else { supported = false; return }
            remainingReferences -= references.count
            inputs = references
        }
        cells[position] = Cell(tile: tile, row: row, offset: offset + 12, value: value, format: format, inputs: inputs)
        positions[id] = position
    }

    private static func inputs(_ nodes: [ProtoMessage], at origin: Position) -> [Position]? {
        if nodes.count == 3, nodes[2].uint(1) == 1 {
            func coordinate(_ node: ProtoMessage, _ field: Int, _ base: Int) -> Int? {
                guard let ref = node.message(field), let raw = ref.optionalUInt(1), raw <= 200_000 else { return nil }
                let distance = Int(raw >> 1)
                let value = raw & 1 == 0 ? distance : -distance - 1
                return ref.uint(2) == 0 ? base + value : value
            }
            var result: [Position] = []
            for node in nodes.prefix(2) {
                guard node.uint(1) == 36, let column = coordinate(node, 26, origin.column),
                      let row = coordinate(node, 27, origin.row) else { return nil }
                result.append(Position(row: row, column: column))
            }
            return result
        }
        guard nodes.count == 2, nodes[0].uint(1) == 67, nodes[1].uint(1) == 16,
              nodes[1].uint(2) == 168, nodes[1].uint(3) == 1,
              let range = nodes[0].message(40), range.uint(5) == 1,
              let columns = range.message(1), columns.uint(1) == 0, columns.uint(2) == 0,
              let rows = range.message(2), let start = rows.optionalUInt(1), let end = rows.optionalUInt(2),
              let first = Int(exactly: Int64(bitPattern: start)), let last = Int(exactly: Int64(bitPattern: end)),
              first >= -min(origin.row, 4096), first <= last, last < 0 else { return nil }
        return (first...last).map { Position(row: origin.row + $0, column: origin.column) }
    }

    func updates(_ changes: [Position: Decimal]) -> [(Cell, [UInt8])]? {
        guard supported else { return nil }
        var values = changes
        var visiting: Set<Position> = []
        func calculate(_ position: Position) -> Decimal? {
            if let value = values[position] { return value }
            guard let cell = cells[position] else { return nil }
            guard let inputs = cell.inputs else { return cell.value }
            guard visiting.count < 128, visiting.insert(position).inserted else { return nil }
            defer { visiting.remove(position) }
            var before = Decimal.zero
            var after = Decimal.zero
            for input in inputs {
                guard var old = cells[input]?.value, var new = calculate(input) else { return nil }
                var p = before, q = after
                guard NSDecimalAdd(&before, &p, &old, .plain) == .noError,
                      NSDecimalAdd(&after, &q, &new, .plain) == .noError else { return nil }
            }
            guard before == cell.value else { return nil }
            values[position] = after
            return after
        }
        for (position, cell) in cells where cell.inputs != nil {
            guard calculate(position) != nil else { return nil }
        }
        var result: [(Cell, [UInt8])] = []
        for (position, value) in values {
            guard let cell = cells[position], let bytes = Self.encode(value) else { return nil }
            if cell.value != value { result.append((cell, bytes)) }
        }
        return result
    }

    func parse(_ text: String, at position: Position) -> Decimal? {
        guard let cell = cells[position], cell.inputs == nil, !text.isEmpty, text.utf8.count <= 100 else { return nil }
        let format = cell.format ?? PagesNumberFormat(kind: .automatic)
        let decimalMark = format.kind == .automatic ? "." : locale.decimalSeparator ?? "."
        var raw = text
        if format.showsThousandsSeparator, let group = locale.groupingSeparator {
            raw = raw.replacingOccurrences(of: group, with: "")
        }
        raw = raw.replacingOccurrences(of: decimalMark, with: ".")
        let negative = raw.hasPrefix("-") || raw.hasPrefix("(")
        let digits = raw.filter { $0.isNumber || $0 == "." }
        guard let parsed = Decimal(string: digits, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        var value = negative ? -parsed : parsed
        if format.kind == .percentage { value /= 100 }
        guard let number = Double(value.description), number.isFinite,
              format.text(number, locale: locale) == text else { return nil }
        return value
    }

    private static func decode(_ bytes: ArraySlice<UInt8>) -> Decimal? {
        let exponent = (Int(bytes.last! & 0x7f) << 7 | Int(bytes[bytes.startIndex + 14]) >> 1) - 0x1820
        guard (-127...127).contains(exponent) else { return nil }
        let high = UInt128(bytes[bytes.startIndex + 14] & 1)
        let coefficient = bytes.prefix(14).reversed().reduce(high) { $0 << 8 | UInt128($1) }
        let sign = bytes.last! & 0x80 == 0 ? "" : "-"
        return Decimal(string: sign + String(coefficient) + "e" + String(exponent), locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func encode(_ value: Decimal) -> [UInt8]? {
        let parts = value.description.split(separator: ".", omittingEmptySubsequences: false)
        let digits = parts.joined().drop(while: { $0 == "-" || $0 == "0" })
        guard digits.count <= 34, let coefficient = UInt128(digits.isEmpty ? "0" : String(digits)) else { return nil }
        let exponent = 0x1820 - (parts.count == 2 ? parts[1].count : 0)
        var bits = coefficient | (UInt128(exponent) << 113)
        if value < 0 { bits |= UInt128(1) << 127 }
        return (0..<16).map { UInt8(truncatingIfNeeded: bits >> (8 * $0)) }
    }
}
