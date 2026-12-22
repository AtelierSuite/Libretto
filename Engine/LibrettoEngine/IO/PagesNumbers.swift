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
        var formula: Formula?
        var formulaKey: UInt64?
        var keyOffset = 0
    }

    var locale: Locale
    var cells: [Position: Cell] = [:]
    var positions: [UUID: Position] = [:]
    var nextFormulaKey: UInt64 = 1
    var definitions: [UInt64: ProtoMessage] = [:]
    var text: [Position: String] = [:]
    var blanks: [Position: PagesNumberFormat] = [:]
    var supported = true
    private(set) var remainingNodes = 250_000
    var remainingReferences = 250_000

    mutating func record(_ id: UUID, at position: Position, tile: UInt64, row: Int, offset: Int,
                         bytes: ArraySlice<UInt8>, format: PagesNumberFormat?, formulas: [UInt64: ProtoMessage]) {
        guard supported else { return }
        guard bytes.count >= 28, bytes.first == 5 else { supported = false; return }
        let flags = bytes.dropFirst(8).prefix(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard flags & 1 == 1, flags & ~0x7261 == 0,
              let value = Self.decode(bytes.dropFirst(12).prefix(16)) else { supported = false; return }
        var formula: Formula?
        var formulaKey: UInt64?
        let keyOffset = 28 + (flags & 0x60).nonzeroBitCount * 4
        if flags & 0x200 != 0 {
            let keyBytes = bytes.dropFirst(keyOffset).prefix(4)
            let key = keyBytes.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            guard keyBytes.count == 4, let archive = formulas[key]?.message(5)?.message(1),
                  archive.fields.count <= min(remainingNodes, 1024),
                  let expression = Formula(archive.messages(1), at: position, budget: &remainingReferences),
                  expression.nodeCount <= remainingNodes else {
                supported = false
                return
            }
            remainingNodes -= max(archive.fields.count, expression.nodeCount)
            formula = expression
            formulaKey = key
            definitions[key] = formulas[key]
        }
        cells[position] = Cell(tile: tile, row: row, offset: offset + 12, value: value, format: format, formula: formula,
                               formulaKey: formulaKey, keyOffset: offset + keyOffset)
        positions[id] = position
    }

    func updates(_ changes: [Position: Decimal], textChanges: [Position: String] = [:], validateCache: Bool = true) -> [(Cell, [UInt8])]? {
        guard supported else { return nil }
        var edited = text
        for (position, value) in textChanges where text[position] != nil { edited[position] = value }
        var values = changes
        var visiting: Set<Position> = []
        func calculate(_ position: Position) -> Decimal? {
            if let value = values[position] { return value }
            guard let cell = cells[position] else { return nil }
            guard let formula = cell.formula else { return cell.value }
            guard visiting.count < 128, visiting.insert(position).inserted else { return nil }
            defer { visiting.remove(position) }
            if validateCache && formula.value(text: text, blanks: blanks, { cells[$0]?.value }) != cell.value { return nil }
            guard let after = formula.value(text: edited, blanks: blanks, calculate) else { return nil }
            values[position] = after
            return after
        }
        for (position, cell) in cells where cell.formula != nil {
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
        guard (cells[position] != nil || blanks[position] != nil), cells[position]?.formula == nil,
              !text.isEmpty, text.utf8.count <= 100 else { return nil }
        let format = cells[position]?.format ?? blanks[position] ?? PagesNumberFormat(kind: .automatic)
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

    static func decode(_ bytes: ArraySlice<UInt8>) -> Decimal? {
        guard bytes.count == 16 else { return nil }
        let exponent = (Int(bytes.last! & 0x7f) << 7 | Int(bytes[bytes.startIndex + 14]) >> 1) - 0x1820
        guard (-127...127).contains(exponent) else { return nil }
        let high = UInt128(bytes[bytes.startIndex + 14] & 1)
        let coefficient = bytes.prefix(14).reversed().reduce(high) { $0 << 8 | UInt128($1) }
        let sign = bytes.last! & 0x80 == 0 ? "" : "-"
        return Decimal(string: sign + String(coefficient) + "e" + String(exponent), locale: Locale(identifier: "en_US_POSIX"))
    }

    static func insertedNumber(_ text: String) -> Decimal? {
        guard text.utf8.count <= 40, let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")),
              value.description == text, let number = Double(text), number.isFinite,
              PagesConverter.numberText(number) == text, encode(value) != nil else { return nil }
        return value
    }

    static func encode(_ value: Decimal) -> [UInt8]? {
        let parts = value.description.split(separator: ".", omittingEmptySubsequences: false)
        let digits = parts.joined().drop(while: { $0 == "-" || $0 == "0" })
        guard digits.count <= 34, let coefficient = UInt128(digits.isEmpty ? "0" : String(digits)) else { return nil }
        let exponent = 0x1820 - (parts.count == 2 ? parts[1].count : 0)
        var bits = coefficient | (UInt128(exponent) << 113)
        if value < 0 { bits |= UInt128(1) << 127 }
        return (0..<16).map { UInt8(truncatingIfNeeded: bits >> (8 * $0)) }
    }
}

extension PagesNumbers {
    struct Relocation {
        var entries: [UInt64: ProtoMessage] = [:]
        var keys: [(Cell, UInt64)] = []
        var values: [(Cell, [UInt8])] = []
    }

    func relocate(rows: [Int?], columns: [Int?], changes: [Position: Decimal], additions: [Position: Decimal],
                  textChanges: [Position: String] = [:], emptied: Set<Position> = []) -> Relocation? {
        var usage: [UInt64: UInt64] = [:]
        for cell in cells.values {
            if let key = cell.formulaKey { usage[key, default: 0] += 1 }
        }
        guard definitions.allSatisfy({ usage[$0.key] == $0.value.uint(2) }),
              updates([:]) != nil else { return nil }
        func inverse(_ order: [Int?]) -> [Int: Int] {
            var map: [Int: Int] = [:]
            for (index, old) in order.enumerated() {
                if let old { map[old] = index }
            }
            return map
        }
        let rowMap = inverse(rows), columnMap = inverse(columns)
        func move(_ position: Position) -> Position? {
            guard let row = rowMap[position.row], let column = columnMap[position.column] else { return nil }
            return Position(row: row, column: column)
        }
        var moved = PagesNumbers(locale: locale)
        for (old, value) in text {
            if let position = move(old) {
                moved.text[position] = value
                moved.blanks[position] = blanks[old]
            }
        }
        for row in rows.indices {
            for column in columns.indices where rows[row] == nil || columns[column] == nil {
                moved.text[Position(row: row, column: column)] = ""
            }
        }

        for (position, value) in additions {
            moved.text[position] = nil
            moved.blanks[position] = nil
            moved.cells[position] = Cell(tile: 0, row: 0, offset: 0, value: value, format: nil, formula: nil)
        }
        var result = Relocation()
        var variants: [UInt64: [[UInt8]: UInt64]] = [:]
        guard let largest = definitions.keys.max(), largest < UInt32.max else { return nil }
        var next = max(nextFormulaKey, largest + 1)
        var inputs: [Position: Decimal] = [:]
        var budget = 250_000
        for old in cells.keys.sorted(by: { ($0.row, $0.column) < ($1.row, $1.column) }) {
            guard let new = move(old), var cell = cells[old] else { continue }
            if emptied.contains(new) {
                guard cell.formula == nil else { return nil }
                moved.text[new] = ""
                moved.blanks[new] = cell.format ?? PagesNumberFormat(kind: .automatic)
                continue
            }
            inputs[new] = changes[old]
            if let key = cell.formulaKey {
                guard var entry = definitions[key], var formula = entry.message(5), var array = formula.message(1),
                      let nodes = Formula.relocated(array.messages(1), from: old, to: new, rows: rowMap, columns: columnMap),
                      let expression = Formula(nodes, at: new, budget: &budget) else { return nil }
                cell.formula = expression
                array.replace(1, withMessages: nodes)
                formula.set(1, message: array)
                let bytes = formula.encoded
                let assigned: UInt64
                if let existing = variants[key]?[bytes] {
                    assigned = existing
                } else {
                    if variants[key] == nil { assigned = key }
                    else {
                        guard next < UInt32.max else { return nil }
                        assigned = next
                        next += 1
                    }
                    variants[key, default: [:]][bytes] = assigned
                }
                entry.set(1, .varint(assigned))
                entry.set(2, .varint((result.entries[assigned]?.uint(2) ?? 0) + 1))
                entry.set(5, message: formula)
                result.entries[assigned] = entry
                if assigned != key { result.keys.append((cell, assigned)) }
            }
            moved.cells[new] = cell
        }
        guard let recalculated = moved.updates(inputs, textChanges: textChanges, validateCache: false) else { return nil }
        result.values = recalculated
        return result
    }
}
