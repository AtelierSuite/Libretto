import Testing
@testable import LibrettoEngine

struct FormulaTests {
    private func value(_ code: String) -> String? {
        var sequences: [String: Int] = [:]
        return Fields.result(of: Fields.words(code), paragraph: Paragraph(), environment: FieldEnvironment(),
                             bookmarks: ["Price": "19.50"], sequences: &sequences)
    }

    @Test func numericExpressions() {
        #expect(value("= 1 + 2 * 3") == "7")
        #expect(value("=(1+2)*3") == "9")
        #expect(value("=ROUND(Price*1.1, 2) \\# \"0.00\"") == "21.45")
        #expect(value("= Price * 2 \\# \"#,##0.00\"") == "39.00")
        #expect(value("=SUM(12, MAX(2, 3), 5)") == "20")
        #expect(value("= 100 * 25%") == "25")
        #expect(value("= 1/0") == nil)
        #expect(value("=MISSING(0)") == nil)
        #expect(value("=1+2 ignored") == nil)
        #expect(value("=" + String(repeating: "(", count: 100) + "1") == nil)
    }

    @Test func logicalFormulasAndPictures() {
        #expect(value("=IF(AND(Price>=19,Price<20),MOD(23,5),0)") == "3")
        #expect(value("=OR(NOT(1),2+2<>5)") == "1")
        #expect(value("=SIGN(1-3)") == "-1")
        #expect(value("=DEFINED(Price)+DEFINED(Absent)") == "1")
        #expect(value("=MOD(9,0)") == nil)
        #expect(value(#"=12 \* Ordinal"#) == "12th")
        #expect(value(#"=42 \* ROMAN"#) == "XLII")
        #expect(value(##"=-1234.5 \# "$#,##0.00;($#,##0.00);'none'""##) == "($1,234.50)")
        #expect(value(##"=0 \# "0.0;(0.0);'none'""##) == "none")
        #expect(value(##"=5 \# "0.0 'kg'""##) == "5.0 kg")
    }

    @Test func conditionalExpressions() {
        #expect(value("IF 10 > 2 \"more than two\" \"less\" \\* Upper") == "MORE THAN TWO")
        #expect(value("IF \"ABC\" = \"abc\" \"Yes\" \"No\"") == "Yes")
        #expect(value("IF 1 >= 2 \"big\" \"small\"") == "small")
        #expect(value("IF 1 ?? 2 \"big\" \"small\"") == nil)
    }

    @Test func tableFormulas() throws {
        func textCell(_ text: String, span: Int = 1, merge: TableCell.VerticalMerge? = nil) -> TableCell {
            var cell = TableCell(blocks: [.paragraph(Paragraph(text: text))])
            cell.gridSpan = span
            cell.verticalMerge = merge
            return cell
        }
        func formulaCell(_ code: String, cached: String = "0", locked: Bool = false) -> TableCell {
            var paragraph = Paragraph()
            paragraph.inlines = Fields.inlines(code: code, result: cached, format: RunFormat())
            if locked {
                paragraph.inlines[0].content = .runChild(xml: #"<w:fldChar w:fldCharType="begin" w:fldLock="1"/>"#, display: nil)
            }
            return TableCell(blocks: [.paragraph(paragraph)])
        }

        var header = TableRow(cells: [textCell("Item"), textCell("Qty"), textCell("Price"), textCell("Line")])
        header.isHeader = true
        let row1 = TableRow(cells: [textCell("Pen"), textCell("3"), textCell("$1,000.00"), formulaCell("=B2*C2 \\# \"$#,##0.00\"")])
        let row2 = TableRow(cells: [textCell("Discount"), textCell("2"), textCell("($250.00)"), formulaCell("=R3C2*R3C3 \\# \"$#,##0.00;($#,##0.00)\"")])
        let row3 = TableRow(cells: [textCell("Locked"), textCell("1"), textCell("-$50.00"), formulaCell("=B4*C4", cached: "$100.00", locked: true)])
        let total = TableRow(cells: [
            textCell("Total"),
            formulaCell("=SUM(ABOVE)"),
            formulaCell("=AVERAGE(C2:C4)"),
            formulaCell("=SUM(D2:D4) \\# \"$#,##0.00\""),
        ])
        let summary = TableRow(cells: [
            textCell("Check"),
            formulaCell("=COUNT(B2;B3;B4)"),
            formulaCell("=PRODUCT(LEFT)"),
            formulaCell("=D5*10% \\# \"$#,##0.00\""),
        ])

        var document = WordDocument()
        document.body = [.table(Table(rows: [header, row1, row2, row3, total, summary], gridColumns: [], hasBorders: false))]
        let refreshed = document.refreshFields(pages: [:], count: 1, fileName: nil)
        #expect(refreshed)

        guard case .table(let updated) = document.body[0] else { Issue.record("Missing table"); return }
        #expect(updated.rows[1].cells[3].plainText == "$3,000.00")
        #expect(updated.rows[2].cells[3].plainText == "($500.00)")
        #expect(updated.rows[3].cells[3].plainText == "$100.00")
        #expect(updated.rows[4].cells[1].plainText == "6")
        #expect(updated.rows[4].cells[2].plainText == "233.33333333333334")
        #expect(updated.rows[4].cells[3].plainText == "$2,600.00")
        #expect(updated.rows[5].cells[1].plainText == "3")
        #expect(updated.rows[5].cells[2].plainText == "3")
        #expect(updated.rows[5].cells[3].plainText == "$260.00")

        let saved = try Fixtures.written(document)
        let reopened = try DOCXReader.document(fromParts: saved)
        guard case .table(let roundTripped) = reopened.body[0] else { Issue.record("Missing table after reopen"); return }
        #expect(roundTripped.rows[4].cells[3].plainText == "$2,600.00")
        #expect(roundTripped.rows[5].cells[3].plainText == "$260.00")
    }

    @Test func tableFormulaCyclesAndMerges() {
        func textCell(_ text: String, merge: TableCell.VerticalMerge? = nil) -> TableCell {
            var cell = TableCell(blocks: [.paragraph(Paragraph(text: text))])
            cell.verticalMerge = merge
            return cell
        }
        func formulaCell(_ code: String, cached: String) -> TableCell {
            var paragraph = Paragraph()
            paragraph.inlines = Fields.inlines(code: code, result: cached, format: RunFormat())
            return TableCell(blocks: [.paragraph(paragraph)])
        }

        let cycleTable = Table(rows: [
            TableRow(cells: [formulaCell("=B1+1", cached: "11"), formulaCell("=A1+1", cached: "22")]),
        ], gridColumns: [], hasBorders: false)
        let mergedTable = Table(rows: [
            TableRow(cells: [textCell("10", merge: .restart)]),
            TableRow(cells: [textCell("10", merge: .continue)]),
            TableRow(cells: [textCell("5")]),
            TableRow(cells: [formulaCell("=SUM(ABOVE)", cached: "0")]),
        ], gridColumns: [], hasBorders: false)
        var doc = WordDocument()
        doc.body = [.table(cycleTable), .table(mergedTable)]
        _ = doc.refreshFields(pages: [:], count: 1, fileName: nil)

        guard case .table(let cycle) = doc.body[0], case .table(let merged) = doc.body[1] else {
            Issue.record("Missing tables")
            return
        }
        #expect(cycle.rows[0].cells[0].plainText == "11")
        #expect(cycle.rows[0].cells[1].plainText == "22")
        #expect(merged.rows[3].cells[0].plainText == "15")
    }

    @Test func tableFormulasReadUnitsAndKeepAmbiguousTotals() {
        func total(_ text: String) -> String? {
            var paragraph = Paragraph()
            paragraph.inlines = Fields.inlines(code: "=SUM(ABOVE)", result: "kept", format: RunFormat())
            let cells = [Paragraph(text: "5"), Paragraph(text: text), paragraph].map { TableCell(blocks: [.paragraph($0)]) }
            var document = WordDocument()
            document.body = [.table(Table(rows: cells.map { TableRow(cells: [$0]) }, gridColumns: [], hasBorders: false))]
            document.refreshFields(pages: [:], count: 1, fileName: nil)
            guard case .table(let table) = document.body[0] else { return nil }
            return table.rows[2].cells[0].plainText
        }
        for text in ["1,000円", "¥1,000", "￥１，０００", "1,000 JPY", "JPY 1,000", "1000 kg", "US$1,000", "1000 €"] {
            #expect(total(text) == "1005", "\(text)")
        }
        for text in ["−50", "-$50", "$-50", "($50)", "(50 kg)"] { #expect(total(text) == "-45", "\(text)") }
        for text in ["", "N/A", "合計一覧"] { #expect(total(text) == "5", "\(text)") }
        #expect(total("50%") == "5.5")
        for text in ["1.234,56", "1,50", "1 000", "2026-12-22", "5-10", "Row 5", "TAX 5", "10万", "50-", "--5"] {
            #expect(total(text) == "kept", "\(text)")
        }
    }

    @Test(arguments: [true, false]) func longFormulaChains(downward: Bool) {
        func cell(_ code: String) -> TableCell {
            var paragraph = Paragraph()
            paragraph.inlines = Fields.inlines(code: code, result: "kept", format: RunFormat())
            return TableCell(blocks: [.paragraph(paragraph)])
        }
        let last = 200
        let rows = (1...last).map { row in
            let end = row == (downward ? last : 1)
            return TableRow(cells: [end ? TableCell(blocks: [.paragraph(Paragraph(text: "1"))])
                : cell("=SUM(A\(row + (downward ? 1 : -1)))+1")])
        }
        var document = WordDocument()
        document.body = [.table(Table(rows: rows, gridColumns: [], hasBorders: false))]
        document.refreshFields(pages: [:], count: 1, fileName: nil)
        guard case .table(let table) = document.body[0] else { Issue.record("Missing table"); return }
        for row in 1...last {
            #expect(table.rows[row - 1].cells[0].plainText == String(downward ? last - row + 1 : row))
        }
    }

    @Test func cellReferencesCountMergedCellsOnce() {
        func text(_ value: String, span: Int = 1) -> TableCell {
            var cell = TableCell(blocks: [.paragraph(Paragraph(text: value))])
            cell.gridSpan = span
            return cell
        }
        func formula(_ code: String) -> TableCell {
            var paragraph = Paragraph()
            paragraph.inlines = Fields.inlines(code: code, result: "kept", format: RunFormat())
            return TableCell(blocks: [.paragraph(paragraph)])
        }
        var document = WordDocument()
        document.body = [.table(Table(rows: [
            TableRow(cells: [text("1"), text("2"), text("3")]),
            TableRow(cells: [text("7", span: 2), text("9")]),
            TableRow(cells: [formula("=B2"), formula("=SUM(A1:B2)"), formula("=SUM(ABOVE)")]),
            TableRow(cells: [formula("=C2"), text(""), text("")]),
        ], gridColumns: [], hasBorders: false))]
        document.refreshFields(pages: [:], count: 1, fileName: nil)
        guard case .table(let table) = document.body[0] else { Issue.record("Missing table"); return }
        #expect(table.rows[2].cells.map(\.plainText) == ["9", "19", "12"])
        #expect(table.rows[3].cells[0].plainText == "kept")
    }
}
